import Darwin
import Foundation

/// Reads the kernel's per-CPU and aggregate tick counters.
///
/// Two separate paths on purpose:
///
/// * `host_statistics(HOST_CPU_LOAD_INFO)` returns **one** small struct with no
///   allocation at all. That is what the steady-state 1 Hz loop uses.
/// * `host_processor_info(PROCESSOR_CPU_LOAD_INFO)` returns a `vm_allocate`d
///   array of 4 ticks per core, which has to be handed back with
///   `vm_deallocate`. It is only called when per-core detail is actually on
///   screen.
///
/// Both counters are 32-bit (`natural_t`) and wrap after a few weeks of uptime.
/// They are therefore differenced with wrapping subtraction (`wrappingTickDelta`)
/// rather than the reset-tolerant `counterDelta`: treating a wrap as "no
/// information" leaves only the busy ticks in the window and reports 100% CPU.
public final class CPUSampler {
    private let host: host_t

    private struct Ticks {
        var user: UInt32
        var system: UInt32
        var idle: UInt32
        var nice: UInt32
    }

    private struct Normalized {
        var user: Double
        var system: Double
        var nice: Double
        var idle: Double
        var usage: Double
    }

    private var previousAggregate: Ticks?
    private var lastAggregate: Normalized?
    private var previousCores: [Ticks] = []
    private var hasPrimedCores = false
    private var lastPerCoreTime: UInt64 = 0
    private var lastPerCoreUsage: [Double] = []

    public init() {
        host = mach_host_self()
    }

    deinit {
        mach_port_deallocate(mach_task_self_, host)
    }

    /// - Parameters:
    ///   - includePerCore: collect per-core detail.
    ///   - maxPerCoreGap: a per-core baseline older than this is stale (the
    ///     module was off for a while); the last known values are returned for
    ///     one frame instead of averaging over the whole gap.
    public func sample(includePerCore: Bool, maxPerCoreGap: TimeInterval = 5.0) -> CPUSample {
        var result = CPUSample()

        if let ticks = readAggregateTicks() {
            let total = UInt64(ticks.user) &+ UInt64(ticks.system) &+ UInt64(ticks.idle) &+ UInt64(ticks.nice)
            if let previous = previousAggregate {
                let deltaUser = wrappingTickDelta(ticks.user, previous.user)
                let deltaSystem = wrappingTickDelta(ticks.system, previous.system)
                let deltaIdle = wrappingTickDelta(ticks.idle, previous.idle)
                let deltaNice = wrappingTickDelta(ticks.nice, previous.nice)
                let deltaTotal = deltaUser &+ deltaSystem &+ deltaIdle &+ deltaNice
                if deltaTotal > 0 {
                    apply(
                        &result,
                        user: deltaUser,
                        system: deltaSystem,
                        nice: deltaNice,
                        idle: deltaIdle
                    )
                } else if let last = lastAggregate {
                    // The kernel's tick counters have not advanced since the
                    // last read (they update coarsely). Keep the previous
                    // valid reading instead of falling through to the default
                    // `idle = 1`, which reported a bogus 0% CPU.
                    result.user = last.user
                    result.system = last.system
                    result.nice = last.nice
                    result.idle = last.idle
                    result.usage = last.usage
                } else if total > 0 {
                    apply(
                        &result,
                        user: UInt64(ticks.user),
                        system: UInt64(ticks.system),
                        nice: UInt64(ticks.nice),
                        idle: UInt64(ticks.idle)
                    )
                }
            } else if total > 0 {
                // First observation: fall back to the since-boot average so a
                // one-shot invocation still prints something meaningful.
                apply(
                    &result,
                    user: UInt64(ticks.user),
                    system: UInt64(ticks.system),
                    nice: UInt64(ticks.nice),
                    idle: UInt64(ticks.idle)
                )
            }
            previousAggregate = ticks
        }

        if includePerCore {
            result.perCore = readPerCore(baselineOnly: false, maxGap: maxPerCoreGap)
            result.perCoreClass = CoreTopology.classes(
                count: result.perCore.count,
                efficiencyCores: SystemProbe.efficiencyCores,
                performanceCores: SystemProbe.performanceCores
            )
        }

        result.coreCount = SystemProbe.logicalCores
        result.physicalCores = SystemProbe.physicalCores
        result.performanceCores = SystemProbe.performanceCores
        result.efficiencyCores = SystemProbe.efficiencyCores

        var loads = [Double](repeating: 0, count: 3)
        if getloadavg(&loads, 3) == 3 {
            result.loadAverage1 = loads[0]
            result.loadAverage5 = loads[1]
            result.loadAverage15 = loads[2]
        }

        return result
    }

    /// Reads the per-core ticks without producing a reading, so the first
    /// expanded sample already has a fresh baseline.
    public func primePerCoreBaseline() {
        _ = readPerCore(baselineOnly: true, maxGap: .infinity)
    }

    /// Forgets the per-core baseline (the module was disabled and re-enabled
    /// without the collapsed-state baseline running in between).
    public func resetPerCoreBaseline() {
        hasPrimedCores = false
        lastPerCoreTime = 0
    }

    private func apply(_ result: inout CPUSample, user: UInt64, system: UInt64, nice: UInt64, idle: UInt64) {
        let total = user &+ system &+ nice &+ idle
        guard total > 0 else { return }
        let scale = 1.0 / Double(total)
        result.user = Double(user) * scale
        result.system = Double(system) * scale
        result.nice = Double(nice) * scale
        result.idle = Double(idle) * scale
        result.usage = clamp01(result.user + result.system + result.nice)
        lastAggregate = Normalized(
            user: result.user,
            system: result.system,
            nice: result.nice,
            idle: result.idle,
            usage: result.usage
        )
    }

    // MARK: - Aggregate

    private func readAggregateTicks() -> Ticks? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride
        )

        let result = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics(host, HOST_CPU_LOAD_INFO, rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }

        let ticks: [UInt32] = withUnsafeBytes(of: info.cpu_ticks) { raw in
            Array(raw.bindMemory(to: UInt32.self))
        }
        guard ticks.count >= Int(CPU_STATE_MAX) else { return nil }

        return Ticks(
            user: ticks[Int(CPU_STATE_USER)],
            system: ticks[Int(CPU_STATE_SYSTEM)],
            idle: ticks[Int(CPU_STATE_IDLE)],
            nice: ticks[Int(CPU_STATE_NICE)]
        )
    }

    // MARK: - Per core

    private func readPerCoreTicks() -> [Ticks]? {
        var coreCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0

        let result = host_processor_info(
            host, PROCESSOR_CPU_LOAD_INFO, &coreCount, &info, &infoCount
        )
        guard result == KERN_SUCCESS, let info else { return nil }

        defer {
            vm_deallocate(
                mach_task_self_,
                vm_address_t(UInt(bitPattern: info)),
                vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride)
            )
        }

        let stride = Int(CPU_STATE_MAX)
        let cores = Int(coreCount)
        guard stride > 0, infoCount >= mach_msg_type_number_t(cores * stride) else { return nil }

        var current = [Ticks]()
        current.reserveCapacity(cores)
        for index in 0..<cores {
            let base = index * stride
            current.append(
                Ticks(
                    user: UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]),
                    system: UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]),
                    idle: UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]),
                    nice: UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)])
                )
            )
        }
        return current
    }

    private func readPerCore(baselineOnly: Bool, maxGap: TimeInterval) -> [Double] {
        guard let current = readPerCoreTicks() else { return [] }
        let cores = current.count
        let now = MachClock.now()
        let elapsed = hasPrimedCores && lastPerCoreTime != 0
            ? machDeltaToSeconds(counterDelta(now, lastPerCoreTime))
            : TimeInterval.infinity
        let canDiff = hasPrimedCores && previousCores.count == cores && elapsed <= maxGap

        var usage = [Double](repeating: 0, count: cores)
        if !baselineOnly {
            if canDiff {
                for index in 0..<cores {
                    let previous = previousCores[index]
                    let cur = current[index]
                    let busy = wrappingTickDelta(cur.user, previous.user)
                        &+ wrappingTickDelta(cur.system, previous.system)
                        &+ wrappingTickDelta(cur.nice, previous.nice)
                    let total = busy &+ wrappingTickDelta(cur.idle, previous.idle)
                    if total > 0 {
                        usage[index] = clamp01(Double(busy) / Double(total))
                    } else if index < lastPerCoreUsage.count {
                        usage[index] = lastPerCoreUsage[index]
                    }
                }
            } else if hasPrimedCores, lastPerCoreUsage.count == cores {
                // Stale baseline: show the last known per-core values for this
                // one frame. The next sample has a fresh delta.
                usage = lastPerCoreUsage
            } else {
                for index in 0..<cores {
                    let cur = current[index]
                    let total = UInt64(cur.user) &+ UInt64(cur.system) &+ UInt64(cur.idle) &+ UInt64(cur.nice)
                    let busy = UInt64(cur.user) &+ UInt64(cur.system) &+ UInt64(cur.nice)
                    usage[index] = total > 0 ? clamp01(Double(busy) / Double(total)) : 0
                }
            }
        }

        previousCores = current
        hasPrimedCores = true
        lastPerCoreTime = now
        if !baselineOnly { lastPerCoreUsage = usage }
        return baselineOnly ? [] : usage
    }
}
