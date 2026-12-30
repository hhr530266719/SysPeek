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
/// * **Lazy path resolution.** Ranking is numeric, so paths are only resolved
///   for the handful of processes that survive the top-K cut — a few per tick
///   instead of several hundred. Names are cheap to re-read per tick (which
///   keeps `exec` replacements accurate); paths are cached per PID and
///   invalidated when the name changes.
/// * **Exact delta windows.** Each process carries its kernel start timestamp,
///   so PID reuse can never be mistaken for a counter delta.
public final class ProcessSampler {
    private struct RawCounters {
        var start: UInt64
        var cpuTime: UInt64
        var userTime: UInt64
        var systemTime: UInt64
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
        /// The process name for which `path` was resolved. A mismatch means the
        /// process called exec (same PID and start time, different image).
        var pathName: String
    }

    private var pidBuffer: [pid_t]
    private var previous: [pid_t: RawCounters] = [:]
    private var nextCounters: [pid_t: RawCounters] = [:]
    private var identities: [pid_t: Identity] = [:]
    private var restrictedPIDs = Set<pid_t>()
    private var scratch: [ProcessSample] = []
    private var nameBuffer = [CChar](repeating: 0, count: 512)
    private var pathBuffer = [CChar](repeating: 0, count: 4 * 1024)
    private var lastTimestamp: UInt64 = 0
    private var ticksSinceSweep = 0
    private let sweepInterval = 120

    public init(capacity: Int = 4096) {
        pidBuffer = [pid_t](repeating: 0, count: max(256, capacity))
    }

    /// Refreshes the per-process counter baseline without publishing a listing.
    /// Cheap enough to run alongside the collapsed menu-bar loop so the first
    /// expanded sample has a fresh delta window instead of zeros.
    public func primeBaseline() {
        let now = MachClock.now()
        let count = fillPIDBuffer()
        guard count > 0 else {
            previous.removeAll(keepingCapacity: true)
            lastTimestamp = 0
            return
        }
        nextCounters.removeAll(keepingCapacity: true)
        nextCounters.reserveCapacity(count)
        pidBuffer.withUnsafeBufferPointer { pids in
            for index in 0..<count {
                let pid = pids[index]
                guard pid > 0, let counters = readCounters(pid: pid) else { continue }
                nextCounters[pid] = counters.raw
            }
        }
        swap(&previous, &nextCounters)
        lastTimestamp = now
    }

    /// Drops the baseline after the module has been disabled for a while.
    public func resetBaseline() {
        previous.removeAll(keepingCapacity: true)
        lastTimestamp = 0
    }

    public func sample(scope: SamplingScope, memoryTotal: UInt64, interval: TimeInterval = 1.0) -> ProcessSampleResult {
        var result = ProcessSampleResult()

        let now = MachClock.now()
        let wall = lastTimestamp == 0 ? 0 : machDeltaToSeconds(counterDelta(now, lastTimestamp))
        // A window much longer than the sampling interval means the sampler
        // was not running for a while. Do not average process CPU over that
        // entire gap; refresh the baseline and wait for the next tick.
        let staleWindow = wall > max(5.0, interval * 2.5)
        lastTimestamp = now

        let count = fillPIDBuffer()
        guard count > 0 else {
            previous.removeAll(keepingCapacity: true)
            return result
        }

        nextCounters.removeAll(keepingCapacity: true)
        nextCounters.reserveCapacity(count)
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

                guard let counters = readCounters(pid: pid) else {
                    // Another user's process: no metrics available to us.
                    restrictedPIDs.insert(pid)
                    continue
                }

                let raw = counters.raw
                nextCounters[pid] = raw

                var item = ProcessSample()
                item.pid = pid
                item.memory = counters.footprint
                item.memoryFraction = memoryTotalDouble > 0
                    ? Double(counters.footprint) / memoryTotalDouble
                    : 0
                item.cpuTime = machDeltaToSeconds(raw.cpuTime)
                item.userTime = machDeltaToSeconds(raw.userTime)
                item.systemTime = machDeltaToSeconds(raw.systemTime)

                if wall > 0, !staleWindow, let last = previous[pid], last.start == raw.start {
                    // NOTE: `rusage_info.ri_user_time` / `ri_system_time` are
                    // documented as nanoseconds but are actually **mach absolute
                    // time** units. On Intel the timebase is 1/1 so the two
                    // coincide; on Apple Silicon it is 125/3, and dividing by
                    // 1e9 under-reports CPU by a factor of ~41.7 — a process
                    // pinning a core reads as 2.4% instead of 100%.
                    item.cpu = machDeltaToSeconds(counterDelta(raw.cpuTime, last.cpuTime)) / wall * 100
                    item.diskRead = Double(counterDelta(raw.diskRead, last.diskRead)) / wall
                    item.diskWrite = Double(counterDelta(raw.diskWrite, last.diskWrite)) / wall
                    item.energyWatts = Double(counterDelta(raw.energyNj, last.energyNj)) / 1_000_000_000 / wall
                    item.wakeups = Double(counterDelta(raw.wakeups, last.wakeups)) / wall

                    let deltaInstructions = counterDelta(raw.instructions, last.instructions)
                    let deltaCycles = counterDelta(raw.cycles, last.cycles)
                    item.ipc = deltaCycles > 0 ? Double(deltaInstructions) / Double(deltaCycles) : 0
                }

                // Names are filled in after ranking — see `attachNames`.
                item.startToken = raw.start
                scratch.append(item)
            }
        }

        result.total = count
        result.readable = scratch.count
        result.restricted = restrictedPIDs.count

        swap(&previous, &nextCounters)
        sweepIdentitiesIfNeeded()

        let total = scratch.count
        guard total > 0 else { return result }

        // Sorting by name needs every name; every other key needs only the top K.
        if scope.processSort == .name {
            attachNames(&scratch, range: 0..<total)
        }

        // Sort lightweight indices instead of moving whole ProcessSample
        // structs around; only the top-K rows are copied into the result.
        let order = sortedOrder(by: scope.processSort, count: total)
        let limit = scope.topProcessCount > 0 ? min(scope.topProcessCount, total) : total
        var ranked = [ProcessSample]()
        ranked.reserveCapacity(limit)
        for position in 0..<limit {
            ranked.append(scratch[order[position]])
        }
        if scope.processSort != .name {
            attachNames(&ranked, range: 0..<limit)
        }
        if scope.processDetails {
            attachPaths(&ranked, range: 0..<limit)
            for index in 0..<limit {
                ranked[index].threads = threadCount(for: ranked[index].pid)
            }
        }

        result.processes = ranked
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

    private func readCounters(pid: pid_t) -> (raw: RawCounters, footprint: UInt64)? {
        var usage = rusage_info_v6()
        // `proc_pid_rusage` is declared as taking `rusage_info_t *` (i.e.
        // `void **`), but the kernel writes the struct at that address
        // directly — the extra level of indirection in the prototype is a lie.
        // So the pointer handed over must *be* `&usage`, not the address of a
        // variable holding `&usage`.
        let status = withUnsafeMutablePointer(to: &usage) { usagePointer -> Int32 in
            usagePointer
                .withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                    proc_pid_rusage(pid, RUSAGE_INFO_V6, rebound)
                }
        }
        guard status == 0 else { return nil }

        let raw = RawCounters(
            start: usage.ri_proc_start_abstime,
            cpuTime: usage.ri_user_time &+ usage.ri_system_time,
            userTime: usage.ri_user_time,
            systemTime: usage.ri_system_time,
            diskRead: usage.ri_diskio_bytesread,
            diskWrite: usage.ri_diskio_byteswritten,
            energyNj: usage.ri_energy_nj,
            instructions: usage.ri_instructions,
            cycles: usage.ri_cycles,
            wakeups: usage.ri_interrupt_wkups &+ usage.ri_pkg_idle_wkups
        )
        return (raw, usage.ri_phys_footprint)
    }

    // MARK: - Identity cache

    private func attachNames(_ items: inout [ProcessSample], range: Range<Int>) {
        for index in range {
            let pid = items[index].pid
            let start = items[index].startToken
            var identity: Identity
            if let cached = identities[pid], cached.start == start {
                identity = cached
            } else {
                identity = Identity(start: start, name: "", path: "", pathName: "")
            }

            var name = ""
            let nameLength = nameBuffer.withUnsafeMutableBytes { raw in
                proc_name(pid, raw.baseAddress, UInt32(raw.count))
            }
            if nameLength > 0 {
                name = String(cString: nameBuffer)
            }
            var pathFromNameFallback = false
            if name.isEmpty {
                // `proc_name` can fail for other users; the path usually still
                // works and gives us the executable name.
                let path = resolvePath(pid: pid) ?? ""
                if !path.isEmpty {
                    identity.path = path
                    name = (path as NSString).lastPathComponent
                    pathFromNameFallback = true
                }
            }
            if name.isEmpty {
                name = "pid \(pid)"
            }
            identity.name = name
            if pathFromNameFallback {
                identity.pathName = name
            }
            identities[pid] = identity
            items[index].name = name
        }
    }

    private func attachPaths(_ items: inout [ProcessSample], range: Range<Int>) {
        for index in range {
            let pid = items[index].pid
            let start = items[index].startToken
            let name = items[index].name
            var identity: Identity
            if let cached = identities[pid], cached.start == start {
                identity = cached
            } else {
                identity = Identity(start: start, name: name, path: "", pathName: "")
            }
            // Resolve once per image; an exec replacement changes the name and
            // therefore invalidates the cached path.
            if identity.path.isEmpty || identity.pathName != identity.name {
                let path = resolvePath(pid: pid) ?? ""
                identity.path = path
                identity.pathName = identity.name
                identities[pid] = identity
            }
            items[index].path = identity.path
        }
    }

    private func resolvePath(pid: pid_t) -> String? {
        // PROC_PIDPATHINFO_MAXSIZE is 4 * MAXPATHLEN, but the macro is not
        // importable into Swift, so the value is spelled out.
        let written = pathBuffer.withUnsafeMutableBytes { raw in
            proc_pidpath(pid, raw.baseAddress, UInt32(raw.count))
        }
        guard written > 0 else { return nil }
        return String(cString: pathBuffer)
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

    private func sortedOrder(by key: ProcessSort, count: Int) -> [Int] {
        var order = Array(0..<count)
        switch key {
        case .cpu:
            order.sort { scratch[$0].cpu > scratch[$1].cpu }
        case .memory:
            order.sort { scratch[$0].memory > scratch[$1].memory }
        case .disk:
            order.sort { scratch[$0].diskTotal > scratch[$1].diskTotal }
        case .energy:
            order.sort { scratch[$0].energyWatts > scratch[$1].energyWatts }
        case .wakeups:
            order.sort { scratch[$0].wakeups > scratch[$1].wakeups }
        case .pid:
            order.sort { scratch[$0].pid < scratch[$1].pid }
        case .name:
            order.sort { scratch[$0].name < scratch[$1].name }
        }
        return order
    }
}
