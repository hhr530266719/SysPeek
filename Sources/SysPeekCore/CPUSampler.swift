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
/// Keeping those split is the difference between a sampler that costs ~2 µs and
/// one that costs ~40 µs and churns VM mappings every tick.
public final class CPUSampler {
    private let host: host_t

    private struct Ticks {
        var user: UInt64
        var system: UInt64
        var idle: UInt64
        var nice: UInt64
    }

    private var previousAggregate: Ticks?
    private var previousCores: [Ticks] = []
    private var hasPrimedCores = false

    public init() {
        host = mach_host_self()
    }

    deinit {
        mach_port_deallocate(mach_task_self_, host)
    }

    public func sample(includePerCore: Bool) -> CPUSample {
        var result = CPUSample()

        if let ticks = readAggregateTicks() {
            if let previous = previousAggregate {
                let deltaUser = counterDelta(ticks.user, previous.user)
                let deltaSystem = counterDelta(ticks.system, previous.system)
                let deltaIdle = counterDelta(ticks.idle, previous.idle)
                let deltaNice = counterDelta(ticks.nice, previous.nice)
                let total = deltaUser &+ deltaSystem &+ deltaIdle &+ deltaNice
                if total > 0 {
                    let scale = 1.0 / Double(total)
                    result.user = Double(deltaUser) * scale
                    result.system = Double(deltaSystem) * scale
                    result.nice = Double(deltaNice) * scale
                    result.idle = Double(deltaIdle) * scale
                    result.usage = clamp01(result.user + result.system + result.nice)
                }
            } else {
                // First observation: fall back to the since-boot average so a
                // one-shot invocation still prints something meaningful.
                let total = ticks.user &+ ticks.system &+ ticks.idle &+ ticks.nice
                if total > 0 {
                    let scale = 1.0 / Double(total)
                    result.user = Double(ticks.user) * scale
                    result.system = Double(ticks.system) * scale
                    result.nice = Double(ticks.nice) * scale
                    result.idle = Double(ticks.idle) * scale
                    result.usage = clamp01(result.user + result.system + result.nice)
                }
            }
            previousAggregate = ticks
        }

        if includePerCore {
            result.perCore = readPerCoreUsage()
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
            user: UInt64(ticks[Int(CPU_STATE_USER)]),
            system: UInt64(ticks[Int(CPU_STATE_SYSTEM)]),
            idle: UInt64(ticks[Int(CPU_STATE_IDLE)]),
            nice: UInt64(ticks[Int(CPU_STATE_NICE)])
        )
    }

    // MARK: - Per core

    private func readPerCoreUsage() -> [Double] {
        var coreCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0

        let result = host_processor_info(
            host, PROCESSOR_CPU_LOAD_INFO, &coreCount, &info, &infoCount
        )
        guard result == KERN_SUCCESS, let info else { return [] }

        defer {
            vm_deallocate(
                mach_task_self_,
                vm_address_t(UInt(bitPattern: info)),
                vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride)
            )
        }

        let stride = Int(CPU_STATE_MAX)
        let cores = Int(coreCount)
        guard stride > 0, infoCount >= mach_msg_type_number_t(cores * stride) else { return [] }

        var current = [Ticks]()
        current.reserveCapacity(cores)
        for index in 0..<cores {
            let base = index * stride
            current.append(
                Ticks(
                    user: UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)])),
                    system: UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)])),
                    idle: UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)])),
                    nice: UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
                )
            )
        }

        var usage = [Double](repeating: 0, count: cores)
        let canDiff = hasPrimedCores && previousCores.count == cores
        for index in 0..<cores {
            let now = current[index]
            if canDiff {
                let previous = previousCores[index]
                let busy = counterDelta(now.user, previous.user)
                    &+ counterDelta(now.system, previous.system)
                    &+ counterDelta(now.nice, previous.nice)
                let total = busy &+ counterDelta(now.idle, previous.idle)
                usage[index] = total > 0 ? clamp01(Double(busy) / Double(total)) : 0
            } else {
                let total = now.user &+ now.system &+ now.idle &+ now.nice
                usage[index] = total > 0 ? clamp01(Double(now.user &+ now.system &+ now.nice) / Double(total)) : 0
            }
        }

        previousCores = current
        hasPrimedCores = true
        return usage
    }
}
