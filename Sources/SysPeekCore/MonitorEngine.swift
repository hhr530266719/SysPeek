import Foundation

/// Orchestrates every sampler and publishes immutable snapshots.
///
/// Threading model:
///
/// * One serial utility-`qos` queue owns every sampler. Samplers are plain
///   classes with mutable state, and confining them to a single queue means no
///   locks appear anywhere in the sampling path.
/// * The published snapshot is swapped under an `os_unfair_lock`, which readers
///   hold for the duration of a struct copy — nanoseconds.
/// * The timer requests a `leeway`, so the kernel is free to coalesce our wakeup
///   with others instead of waking the CPU on our behalf. On a laptop that is
///   the difference between "monitoring costs nothing" and "monitoring costs a
///   few percent of battery per hour".
public final class MonitorEngine: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var interval: TimeInterval = 1.0
        public var leeway: TimeInterval = 0.1
        public var scope: SamplingScope = .standard
        public var historyCapacity: Int = 180
        /// Sensor temperatures are re-read on this cadence rather than every
        /// tick: the HID read costs ~15 ms, and temperature is slow-moving.
        public var thermalRefreshInterval: TimeInterval = 3.0
        /// SoC energy counters are cumulative, so a longer interval both costs
        /// less and averages better.
        public var mediaRefreshInterval: TimeInterval = 2.0

        public init() {}

        public static var `default`: Configuration { Configuration() }
    }

    public struct History: Sendable {
        public var cpu: [Double] = []
        public var memory: [Double] = []
        public var networkDown: [Double] = []
        public var networkUp: [Double] = []
        public var diskRead: [Double] = []
        public var diskWrite: [Double] = []
        public var gpu: [Double] = []

        public init() {}
    }

    public struct Statistics: Sendable {
        public var ticks: UInt64 = 0
        public var lastSampleDuration: TimeInterval = 0
        public var averageSampleDuration: TimeInterval = 0
        public var peakSampleDuration: TimeInterval = 0
        /// Sampling cost as a fraction of the sampling interval — the honest
        /// measure of what the monitor costs you.
        public var overheadFraction: Double = 0

        public init() {}
    }

    // Samplers — all confined to `queue`.
    private let cpuSampler = CPUSampler()
    private let memorySampler = MemorySampler()
    private let processSampler = ProcessSampler()
    private let networkSampler = NetworkSampler()
    private let diskSampler = DiskSampler()
    private let batterySampler = BatterySampler()
    private let thermalSampler = ThermalSampler()
    private let gpuSampler = GPUSampler()
    private let mediaSampler = MediaEngineSampler()

    private let queue = DispatchQueue(label: "com.syspeek.engine", qos: .utility)
    private let lock = UnfairLock()

    private var timer: DispatchSourceTimer?
    private var running = false

    private var lockScope: SamplingScope
    private var lockLatest = Snapshot()
    private var lockHistory = History()
    private var lockStatistics = Statistics()

    private var cpuHistory: RingBuffer<Double>
    private var memoryHistory: RingBuffer<Double>
    private var networkDownHistory: RingBuffer<Double>
    private var networkUpHistory: RingBuffer<Double>
    private var diskReadHistory: RingBuffer<Double>
    private var diskWriteHistory: RingBuffer<Double>
    private var gpuHistory: RingBuffer<Double>

    private let bootDate: Date
    private let systemInfo: SystemInfo
    private var durationAccumulator: Double = 0

    /// Invoked on the engine queue after every tick.
    public var onUpdate: ((Snapshot) -> Void)?

    public init(configuration: Configuration = Configuration()) {
        lockScope = configuration.scope
        let capacity = max(2, configuration.historyCapacity)
        cpuHistory = RingBuffer(capacity: capacity)
        memoryHistory = RingBuffer(capacity: capacity)
        networkDownHistory = RingBuffer(capacity: capacity)
        networkUpHistory = RingBuffer(capacity: capacity)
        diskReadHistory = RingBuffer(capacity: capacity)
        diskWriteHistory = RingBuffer(capacity: capacity)
        gpuHistory = RingBuffer(capacity: capacity)
        self.configuration = configuration
        thermalSampler.refreshInterval = configuration.thermalRefreshInterval
        mediaSampler.refreshInterval = configuration.mediaRefreshInterval

        var info = SystemProbe.info()
        bootDate = Date().addingTimeInterval(-info.uptime)
        info.uptime = SystemProbe.uptime()
        systemInfo = info
    }

    public private(set) var configuration: Configuration

    // MARK: - Reading state

    public var latest: Snapshot {
        lock.withLock { lockLatest }
    }

    public var history: History {
        lock.withLock { lockHistory }
    }

    public var statistics: Statistics {
        lock.withLock { lockStatistics }
    }

    public var scope: SamplingScope {
        lock.withLock { lockScope }
    }

    /// Mutates the sampling scope. Takes effect on the next tick.
    ///
    /// A real change resets the sampling statistics: the collapsed state runs
    /// two Mach calls (~0.05 ms) and the expanded state reads every process
    /// (~6-10 ms), so averaging across both makes the footer's "采样开销"
    /// meaningless (and under-reports the open popover by an order of magnitude).
    public func updateScope(_ mutate: (inout SamplingScope) -> Void) {
        lock.withLock {
            var scope = lockScope
            mutate(&scope)
            guard scope != lockScope else { return }
            lockScope = scope
            durationAccumulator = 0
            lockStatistics = Statistics()
        }
    }

    /// Changes the cadence on a running engine.
    ///
    /// Combined with `updateScope` this is what lets the menu bar app drop to
    /// two Mach calls every few seconds while the popover is closed, and go back
    /// to a full process table when it is open.
    public func updateInterval(_ interval: TimeInterval, leeway: TimeInterval? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            self.configuration.interval = max(0.1, interval)
            if let leeway { self.configuration.leeway = leeway }
            self.rescheduleTimer()
        }
    }

    private func rescheduleTimer() {
        guard let timer else { return }
        let leewayMilliseconds = Int((configuration.leeway * 1000).rounded())
        timer.schedule(
            deadline: .now() + configuration.interval,
            repeating: configuration.interval,
            leeway: .milliseconds(max(1, leewayMilliseconds))
        )
    }

    // MARK: - Lifecycle

    /// Runs one throwaway pass so that every delta-based metric has a baseline.
    ///
    /// Call this before the first real reading, then wait at least ~200 ms;
    /// otherwise CPU, network and disk rates have no interval to divide by and
    /// come back as zero.
    @discardableResult
    public func prime() -> Snapshot {
        // Hopping onto the engine queue keeps every sampler single-threaded even
        // when a caller samples ad hoc while the timer is running.
        queue.sync { performSample(scope: scope, publish: false) }
    }

    /// Samples once and returns the result, blocking the caller until done.
    @discardableResult
    public func sampleNow() -> Snapshot {
        queue.sync { performSample(scope: scope, publish: true) }
    }

    /// Queues one extra sample without blocking the caller. Handy right after
    /// `updateScope` when the UI has just expanded and would otherwise wait a
    /// full interval for the newly enabled sections to arrive.
    public func sampleNowAsync() {
        queue.async { [weak self] in
            guard let self else { return }
            _ = self.performSample(scope: self.scope, publish: true)
        }
    }

    public func start() {
        queue.async { [weak self] in
            guard let self, !self.running else { return }
            self.running = true

            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            let leewayMilliseconds = Int((self.configuration.leeway * 1000).rounded())
            timer.schedule(
                deadline: .now(),
                repeating: self.configuration.interval,
                leeway: .milliseconds(max(1, leewayMilliseconds))
            )
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                _ = self.performSample(scope: self.scope, publish: true)
            }
            self.timer = timer
            timer.resume()
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.timer?.cancel()
            self.timer = nil
            self.running = false
        }
    }

    public func clearHistory() {
        // The ring buffers belong to the engine queue; mutate them there.
        queue.sync {
            cpuHistory.removeAll()
            memoryHistory.removeAll()
            networkDownHistory.removeAll()
            networkUpHistory.removeAll()
            diskReadHistory.removeAll()
            diskWriteHistory.removeAll()
            gpuHistory.removeAll()
        }
        lock.withLock {
            lockHistory = History()
            lockStatistics = Statistics()
            durationAccumulator = 0
        }
    }

    // MARK: - Sampling

    private func performSample(scope: SamplingScope, publish: Bool) -> Snapshot {
        let start = MachClock.now()

        var snapshot = Snapshot()
        snapshot.timestamp = Date()

        snapshot.cpu = cpuSampler.sample(includePerCore: scope.perCore)

        snapshot.memory = memorySampler.sample()

        if scope.processes {
            let result = processSampler.sample(
                scope: scope,
                memoryTotal: memorySamplerTotal()
            )
            snapshot.processes = result.processes
            snapshot.processCount = result.total
            snapshot.processReadableCount = result.readable
            snapshot.processRestrictedCount = result.restricted
        }

        if scope.network {
            snapshot.network = networkSampler.sample()
        }
        if scope.disk {
            snapshot.disk = diskSampler.sample()
        }
        if scope.battery {
            snapshot.battery = batterySampler.sample()
        }
        if scope.gpu {
            snapshot.gpu = gpuSampler.sample()
        }
        if scope.media {
            snapshot.media = mediaSampler.sample()
        }
        if scope.thermal {
            snapshot.thermal = thermalSampler.sample()
        }

        // Battery also feeds the thermal panel; the property read is cached in
        // the IORegistry so this costs nothing measurable.
        if scope.battery, snapshot.thermal.batteryTemperature == nil {
            snapshot.thermal.batteryTemperature = snapshot.battery.temperature
        }

        var info = systemInfo
        info.uptime = Date().timeIntervalSince(bootDate)
        snapshot.system = info

        let elapsed = machDeltaToSeconds(counterDelta(MachClock.now(), start))
        snapshot.sampleDuration = elapsed

        if publish {
            publishSnapshot(snapshot)
        }
        return snapshot
    }

    private func memorySamplerTotal() -> UInt64 {
        SystemProbe.memoryTotal
    }

    private func publishSnapshot(_ snapshot: Snapshot) {
        lock.withLock {
            lockLatest = snapshot

            cpuHistory.append(snapshot.cpu.usage)
            memoryHistory.append(snapshot.memory.usedFraction)
            networkDownHistory.append(snapshot.network.received)
            networkUpHistory.append(snapshot.network.sent)
            diskReadHistory.append(snapshot.disk.readBytesPerSecond)
            diskWriteHistory.append(snapshot.disk.writeBytesPerSecond)
            gpuHistory.append(snapshot.gpu.utilization)

            var history = History()
            history.cpu = cpuHistory.elements
            history.memory = memoryHistory.elements
            history.networkDown = networkDownHistory.elements
            history.networkUp = networkUpHistory.elements
            history.diskRead = diskReadHistory.elements
            history.diskWrite = diskWriteHistory.elements
            history.gpu = gpuHistory.elements
            lockHistory = history

            var stats = lockStatistics
            stats.ticks += 1
            stats.lastSampleDuration = snapshot.sampleDuration
            durationAccumulator += snapshot.sampleDuration
            stats.averageSampleDuration = durationAccumulator / Double(stats.ticks)
            stats.peakSampleDuration = max(stats.peakSampleDuration, snapshot.sampleDuration)
            let interval = max(0.001, configuration.interval)
            stats.overheadFraction = stats.averageSampleDuration / interval
            lockStatistics = stats
        }

        onUpdate?(snapshot)
    }
}
