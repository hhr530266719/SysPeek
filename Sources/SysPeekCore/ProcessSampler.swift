import Darwin
import Foundation

/// Result of one process-sampling pass.
public struct ProcessSampleResult: Sendable {
    public var processes: [ProcessSample] = []
    /// Every PID the kernel reported.
    public var total: Int = 0
    /// PIDs whose full metrics were readable (`proc_pid_rusage` succeeded).
    public var readable: Int = 0
    public var restricted: Int = 0

    public init() {}
}

/// Per-process sampling built on `proc_pid_rusage(RUSAGE_INFO_V6)`.
///
/// ## Why some processes have no numbers
///
/// `proc_pid_rusage` returns `EPERM` for processes owned by another user. This
/// is a hard macOS restriction, not a limitation of this code: `/bin/ps` and
/// `/usr/bin/top` get around it by being **setuid root** and carrying the
/// `com.apple.system-task-ports.read` entitlement, and Activity Monitor is a
/// system app. Unprivileged, the kernel also zeroes `kinfo_proc.p_pctcpu`, so
/// `sysctl(KERN_PROC_ALL)` is no help either. Running under `sudo` lifts the
/// restriction and every process becomes readable.
///
/// SysPeek therefore instruments everything it is allowed to and reports the
/// remainder honestly as "restricted" instead of silently showing them as idle.
///
/// ## Performance notes
///
/// * **One syscall per process per tick.** V6 returns CPU time, physical
///   footprint, disk I/O, energy in nanojoules, wakeups, retired instructions
///   and cycles in a single call. The alternatives (`ps`, `top`, or several
///   `proc_pidinfo` calls) cost one to two orders of magnitude more.
/// * **Lazy name resolution.** Ranking is numeric, so names and paths are only
///   resolved for the handful of processes that survive the top-K cut — a few
///   per tick instead of several hundred. Each name is cached per PID, so a
///   process pays the `proc_pidpath` cost exactly once, on the tick it first
///   appears in the list.
/// * **Exact delta windows.** Each process carries its kernel start timestamp,
///   so PID reuse can never be mistaken for a counter delta.
public final class ProcessSampler {
    private struct RawCounters {
        var start: UInt64
        var cpuTime: UInt64
        var diskRead: UInt64
        var diskWrite: UInt64
        var energyNj: UInt64
        var instructions: UInt64
        var cycles: UInt64
        var wakeups: UInt64
    }

    private struct Identity {
        var start: UInt64
        var name: String
        var path: String
    }

    private var pidBuffer: [pid_t]
    private var previous: [pid_t: RawCounters] = [:]
    private var identities: [pid_t: Identity] = [:]
    private var restrictedPIDs = Set<pid_t>()
    private var scratch: [ProcessSample] = []
    private var lastTimestamp: UInt64 = 0
    private var ticksSinceSweep = 0
    private let sweepInterval = 120

    public init(capacity: Int = 4096) {
        pidBuffer = [pid_t](repeating: 0, count: max(256, capacity))
    }

    public func sample(scope: SamplingScope, memoryTotal: UInt64) -> ProcessSampleResult {
        var result = ProcessSampleResult()

        let now = MachClock.now()
        let wall = lastTimestamp == 0 ? 0 : machDeltaToSeconds(counterDelta(now, lastTimestamp))
        lastTimestamp = now

        let count = fillPIDBuffer()
        guard count > 0 else {
            previous.removeAll(keepingCapacity: true)
            return result
        }

        var next = [pid_t: RawCounters](minimumCapacity: count)
        restrictedPIDs.removeAll(keepingCapacity: true)
        scratch.removeAll(keepingCapacity: true)
        scratch.reserveCapacity(count)

        let memoryTotalDouble = Double(memoryTotal)

        pidBuffer.withUnsafeBufferPointer { pids in
            for index in 0..<count {
                let pid = pids[index]
                guard pid > 0 else {
                    // PID 0 is the kernel task. It is not instrumentable without
                    // root either, so it counts as restricted rather than
                    // silently disappearing from the totals.
                    if pid == 0 { restrictedPIDs.insert(0) }
                    continue
                }

                var usage = rusage_info_v6()
                // `proc_pid_rusage` is declared as taking `rusage_info_t *`
                // (i.e. `void **`), but the kernel writes the struct at that
                // address directly — the extra level of indirection in the
                // prototype is a lie. So the pointer handed over must *be*
                // `&usage`, not the address of a variable holding `&usage`.
                let status = withUnsafeMutablePointer(to: &usage) { usagePointer -> Int32 in
                    usagePointer
                        .withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                            proc_pid_rusage(pid, RUSAGE_INFO_V6, rebound)
                        }
                }

                if status != 0 {
                    // Another user's process: no metrics available to us.
                    restrictedPIDs.insert(pid)
                    continue
                }

                let cpuTime = usage.ri_user_time &+ usage.ri_system_time
                let wakeups = usage.ri_interrupt_wkups &+ usage.ri_pkg_idle_wkups
                let raw = RawCounters(
                    start: usage.ri_proc_start_abstime,
                    cpuTime: cpuTime,
                    diskRead: usage.ri_diskio_bytesread,
                    diskWrite: usage.ri_diskio_byteswritten,
                    energyNj: usage.ri_energy_nj,
                    instructions: usage.ri_instructions,
                    cycles: usage.ri_cycles,
                    wakeups: wakeups
                )
                next[pid] = raw

                var item = ProcessSample()
                item.pid = pid
                item.memory = usage.ri_phys_footprint
                item.memoryFraction = memoryTotalDouble > 0
                    ? Double(usage.ri_phys_footprint) / memoryTotalDouble
                    : 0
                item.cpuTime = machDeltaToSeconds(cpuTime)
                item.userTime = machDeltaToSeconds(usage.ri_user_time)
                item.systemTime = machDeltaToSeconds(usage.ri_system_time)

                if wall > 0, let last = previous[pid], last.start == raw.start {
                    // NOTE: `rusage_info.ri_user_time` / `ri_system_time` are
                    // documented as nanoseconds but are actually **mach absolute
                    // time** units. On Intel the timebase is 1/1 so the two
                    // coincide; on Apple Silicon it is 125/3, and dividing by
                    // 1e9 under-reports CPU by a factor of ~41.7 — a process
                    // pinning a core reads as 2.4% instead of 100%.
                    item.cpu = machDeltaToSeconds(counterDelta(cpuTime, last.cpuTime)) / wall * 100
                    item.diskRead = Double(counterDelta(raw.diskRead, last.diskRead)) / wall
                    item.diskWrite = Double(counterDelta(raw.diskWrite, last.diskWrite)) / wall
                    item.energyWatts = Double(counterDelta(raw.energyNj, last.energyNj)) / 1_000_000_000 / wall
                    item.wakeups = Double(counterDelta(wakeups, last.wakeups)) / wall

                    let deltaInstructions = counterDelta(raw.instructions, last.instructions)
                    let deltaCycles = counterDelta(raw.cycles, last.cycles)
                    item.ipc = deltaCycles > 0 ? Double(deltaInstructions) / Double(deltaCycles) : 0
                }

                // Names are filled in after ranking — see `attachIdentities`.
                item.startToken = raw.start
                scratch.append(item)
            }
        }

        result.total = count
        result.readable = scratch.count
        result.restricted = restrictedPIDs.count

        previous = next
        sweepIdentitiesIfNeeded()

        let total = scratch.count
        guard total > 0 else { return result }

        // Sorting by name needs every name; every other key needs only the top K.
        if scope.processSort == .name {
            attachIdentities(range: 0..<total, detailed: scope.processDetails)
        }

        sortInPlace(by: scope.processSort)

        let limit = scope.topProcessCount > 0 ? min(scope.topProcessCount, total) : total
        if scope.processSort != .name {
            attachIdentities(range: 0..<limit, detailed: scope.processDetails)
        }
        for index in 0..<limit {
            if scope.processDetails {
                scratch[index].threads = threadCount(for: scratch[index].pid)
            }
        }

        result.processes = Array(scratch[0..<limit])
        return result
    }

    // MARK: - PID enumeration

    private func fillPIDBuffer() -> Int {
        let capacity = pidBuffer.count
        let returned = pidBuffer.withUnsafeMutableBytes { raw -> Int32 in
            proc_listallpids(raw.baseAddress, Int32(capacity * MemoryLayout<pid_t>.size))
        }

        let count = Int(returned)
        // `proc_listallpids` reports the number of PIDs written. If we ran out
        // of room, ask how much is needed and grow — this happens once, ever.
        if count >= capacity - 4 {
            let needed = Int(proc_listallpids(nil, 0)) + 256
            if needed > capacity {
                pidBuffer = [pid_t](repeating: 0, count: needed)
            }
        }
        return min(count, capacity)
    }

    // MARK: - Identity cache

    private func attachIdentities(range: Range<Int>, detailed: Bool) {
        for index in range where scratch[index].name.isEmpty {
            let pid = scratch[index].pid
            let start = scratch[index].startToken
            let identity = identity(for: pid, start: start, detailed: detailed)
            scratch[index].name = identity.name
            if detailed {
                scratch[index].path = identity.path
            }
        }
    }

    private func identity(for pid: pid_t, start: UInt64, detailed: Bool) -> Identity {
        if let cached = identities[pid], cached.start == start {
            return cached
        }
        let resolved = resolveIdentity(pid: pid, start: start, detailed: detailed)
        identities[pid] = resolved
        return resolved
    }

    private func resolveIdentity(pid: pid_t, start: UInt64, detailed: Bool) -> Identity {
        // `proc_pidpath` is the one accessor that works for *every* process,
        // including other users'. `proc_name` is cheaper but returns EPERM for
        // those, so it is tried first and the path is the fallback.
        var name = ""
        var nameBuffer = [CChar](repeating: 0, count: 512)
        if proc_name(pid, &nameBuffer, UInt32(nameBuffer.count)) > 0 {
            name = String(cString: nameBuffer)
        }

        var path = ""
        if detailed || name.isEmpty {
            // PROC_PIDPATHINFO_MAXSIZE is 4 * MAXPATHLEN, but the macro is not
            // importable into Swift, so the value is spelled out.
            let pathMaxSize = 4 * 1024
            var pathBuffer = [CChar](repeating: 0, count: pathMaxSize)
            if proc_pidpath(pid, &pathBuffer, UInt32(pathMaxSize)) > 0 {
                path = String(cString: pathBuffer)
            }
        }

        if name.isEmpty, !path.isEmpty {
            name = (path as NSString).lastPathComponent
        }
        if name.isEmpty {
            name = "pid \(pid)"
        }
        return Identity(start: start, name: name, path: path)
    }

    private func sweepIdentitiesIfNeeded() {
        ticksSinceSweep += 1
        guard ticksSinceSweep >= sweepInterval else { return }
        ticksSinceSweep = 0
        // Restricted PIDs never enter `previous`, so keep their names too.
        identities = identities.filter { previous[$0.key] != nil || restrictedPIDs.contains($0.key) }
    }

    // MARK: - Extra detail

    private func threadCount(for pid: pid_t) -> Int {
        var info = proc_taskinfo()
        let size = MemoryLayout<proc_taskinfo>.size
        let written = withUnsafeMutablePointer(to: &info) { pointer -> Int32 in
            proc_pidinfo(pid, PROC_PIDTASKINFO, 0, pointer, Int32(size))
        }
        guard written == Int32(size) else { return 0 }
        return Int(info.pti_threadnum)
    }

    // MARK: - Ranking

    private func sortInPlace(by key: ProcessSort) {
        switch key {
        case .cpu:
            scratch.sort { $0.cpu > $1.cpu }
        case .memory:
            scratch.sort { $0.memory > $1.memory }
        case .disk:
            scratch.sort { $0.diskTotal > $1.diskTotal }
        case .energy:
            scratch.sort { $0.energyWatts > $1.energyWatts }
        case .wakeups:
            scratch.sort { $0.wakeups > $1.wakeups }
        case .pid:
            scratch.sort { $0.pid < $1.pid }
        case .name:
            scratch.sort { $0.name < $1.name }
        }
    }
}
