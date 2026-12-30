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
///   with others instead of waking the CPU on our behalf.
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
        /// Sample timestamps parallel to every series above, so sparklines can
        /// keep a true time axis across interval changes.
        public var timestamps: [Date] = []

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
    private let gpuSampler = GPUSampler()
    // The media and thermal samplers are expensive to construct (IOReport
    // channel enumeration, AppleSMC, IOHID client), so they are created only
    // when a snapshot actually needs them.
    private lazy var thermalSampler: ThermalSampler = {
        let sampler = ThermalSampler()
        sampler.refreshInterval = configuration.thermalRefreshInterval
        return sampler
    }()
    private lazy var mediaSampler: MediaEngineSampler = {
        let sampler = MediaEngineSampler()
        sampler.refreshInterval = configuration.mediaRefreshInterval
        return sampler
    }()

    private let queue = DispatchQueue(label: "com.syspeek.engine", qos: .utility)
    private let queueKey = DispatchSpecificKey<Bool>()
    private let lock = UnfairLock()

    private var timer: DispatchSourceTimer?
    private var running = false

    private var lockScope: SamplingScope
    private var lockLatest = Snapshot()
    private var lockHistory = History()
    private var lockStatistics = Statistics()
    private var storedConfiguration: Configuration
    private var _onUpdate: ((Snapshot) -> Void)?

    private var cpuHistory: RingBuffer<Double>
    private var memoryHistory: RingBuffer<Double>
    private var networkDownHistory: RingBuffer<Double>
    private var timestampHistory: RingBuffer<Double>

    private let systemInfo: SystemInfo
    private var durationAccumulator: Double = 0

    /// Invoked on the engine queue after every tick. Assigning or clearing it
    /// from another thread is synchronized.
    public var onUpdate: ((Snapshot) -> Void)? {
        get { lock.withLock { _onUpdate } }
        set { lock.withLock { _onUpdate = newValue } }
    }

    public init(configuration: Configuration = Configuration()) {
        var normalized = configuration
        if !normalized.interval.isFinite {
            normalized.interval = 1.0
        } else {
            normalized.interval = max(0.05, normalized.interval)
        }
        if !normalized.leeway.isFinite || normalized.leeway < 0 {
            normalized.leeway = 0.1
        }

        storedConfiguration = normalized
        lockScope = normalized.scope
        let capacity = max(2, normalized.historyCapacity)
        cpuHistory = RingBuffer(capacity: capacity)
        memoryHistory = RingBuffer(capacity: capacity)
        networkDownHistory = RingBuffer(capacity: capacity)
        timestampHistory = RingBuffer(capacity: capacity)
        systemInfo = SystemProbe.info()
        queue.setSpecific(key: queueKey, value: true)
    }

    public var configuration: Configuration {
        lock.withLock { storedConfiguration }
    }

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
    /// meaningless.
    public func updateScope(_ mutate: (inout SamplingScope) -> Void) {
        let current = lock.withLock { lockScope }
        var scope = current
        // Called outside the lock: a closure that reads `engine.scope` (or
        // calls back into the engine) would otherwise deadlock on the
        // non-recursive unfair lock.
        mutate(&scope)
        guard scope != current else { return }

        var catchUpProcesses = false
        var catchUpPerCore = false
        lock.withLock {
            guard scope != lockScope else { return }
            let old = lockScope
            lockScope = scope
            durationAccumulator = 0
            lockStatistics = Statistics()
            catchUpProcesses = scope.processes && !old.processes && !old.processBaseline
            catchUpPerCore = scope.perCore && !old.perCore && !old.perCoreBaseline
        }
        if catchUpProcesses || catchUpPerCore {
            scheduleCatchUp(processes: catchUpProcesses, perCore: catchUpPerCore)
        }
    }

    /// A module was enabled without a kept baseline (library callers that flip
    /// scope on and off). Reset the stale baseline and take a short follow-up
    /// sample so the UI does not sit on one zeroed frame.
    private func scheduleCatchUp(processes: Bool, perCore: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            if processes { self.processSampler.resetBaseline() }
            if perCore { self.cpuSampler.resetPerCoreBaseline() }
            self.queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, self.running else { return }
                _ = self.performSample(scope: self.scope, publish: true)
            }
        }
    }

    /// Changes the cadence on a running engine.
    public func updateInterval(_ interval: TimeInterval, leeway: TimeInterval? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            let safeInterval = interval.isFinite ? max(0.05, interval) : 1.0
            self.lock.withLock {
                self.storedConfiguration.interval = safeInterval
                if let leeway {
                    self.storedConfiguration.leeway = leeway.isFinite ? max(0, leeway) : 0.1
                }
            }
            self.rescheduleTimer()
        }
    }

    private func rescheduleTimer() {
        guard let timer else { return }
        let interval = max(0.05, configuration.interval)
        let leewayMilliseconds = Int((configuration.leeway * 1000).rounded())
        timer.schedule(
            deadline: .now() + interval,
            repeating: interval,
            leeway: .milliseconds(max(1, leewayMilliseconds))
        )
    }

    // MARK: - Lifecycle

    private func onQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) == true {
            return body()
        }
        return queue.sync(execute: body)
    }

    /// Runs one throwaway pass so that every delta-based metric has a baseline.
    ///
    /// Call this before the first real reading, then wait at least ~200 ms;
    /// otherwise CPU, network and disk rates have no interval to divide by and
    /// come back as zero.
    @discardableResult
    public func prime() -> Snapshot {
        onQueue { performSample(scope: scope, publish: false) }
    }

    /// Runs the throwaway baseline pass without blocking the caller.
    public func primeAsync() {
        queue.async { [weak self] in
            guard let self else { return }
            _ = self.performSample(scope: self.scope, publish: false)
        }
    }

    /// Samples once and returns the result, blocking the caller until done.
    @discardableResult
    public func sampleNow() -> Snapshot {
        onQueue { performSample(scope: scope, publish: true) }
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

            let interval = max(0.05, self.configuration.interval)
            let leewayMilliseconds = Int((self.configuration.leeway * 1000).rounded())
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            // Wait one full interval before the first tick: firing immediately
            // after `prime()` produced a sub-millisecond delta window whose
            // rates were noise (and polluted history/statistics).
            timer.schedule(
                deadline: .now() + interval,
                repeating: interval,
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
        onQueue {
            cpuHistory.removeAll()
            memoryHistory.removeAll()
            networkDownHistory.removeAll()
            timestampHistory.removeAll()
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
        let interval = configuration.interval

        var snapshot = Snapshot()
        snapshot.timestamp = Date()

        snapshot.cpu = cpuSampler.sample(
            includePerCore: scope.perCore,
            maxPerCoreGap: max(5.0, interval * 2.5)
        )
        if !scope.perCore, scope.perCoreBaseline {
            cpuSampler.primePerCoreBaseline()
        }

        snapshot.memory = memorySampler.sample()

        if scope.processes {
            let result = processSampler.sample(
                scope: scope,
                memoryTotal: memorySamplerTotal(),
                interval: interval
            )
            snapshot.processes = result.processes
            snapshot.processCount = result.total
            snapshot.processReadableCount = result.readable
            snapshot.processRestrictedCount = result.restricted
        } else if scope.processBaseline {
            processSampler.primeBaseline()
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

        // Battery and thermal each know different things: the IORegistry
        // temperature disappeared on macOS 27 while HID still publishes the gas
        // gauge sensor; on other machines only the IORegistry has it.
        if scope.battery, snapshot.thermal.batteryTemperature == nil {
            snapshot.thermal.batteryTemperature = snapshot.battery.temperature
        }
        if scope.battery, snapshot.battery.temperature == nil,
           let temperature = snapshot.thermal.batteryTemperature {
            snapshot.battery.temperature = temperature
        }

        var info = systemInfo
        info.uptime = SystemProbe.uptime()
        snapshot.system = info

        let elapsed = machDeltaToSeconds(counterDelta(MachClock.now(), start))
        snapshot.sampleDuration = elapsed

        if publish {
            publishSnapshot(snapshot, interval: interval)
        }
        return snapshot
    }

    private func memorySamplerTotal() -> UInt64 {
        SystemProbe.memoryTotal
    }

    private func publishSnapshot(_ snapshot: Snapshot, interval: TimeInterval) {
        var callback: ((Snapshot) -> Void)?
        lock.withLock {
            lockLatest = snapshot

            cpuHistory.append(snapshot.cpu.usage)
            memoryHistory.append(snapshot.memory.usedFraction)
            networkDownHistory.append(snapshot.network.received)
            timestampHistory.append(snapshot.timestamp.timeIntervalSinceReferenceDate)

            var history = History()
            history.cpu = cpuHistory.elements
            history.memory = memoryHistory.elements
            history.networkDown = networkDownHistory.elements
            history.timestamps = timestampHistory.elements.map { Date(timeIntervalSinceReferenceDate: $0) }
            lockHistory = history

            var stats = lockStatistics
            stats.ticks += 1
            stats.lastSampleDuration = snapshot.sampleDuration
            durationAccumulator += snapshot.sampleDuration
            stats.averageSampleDuration = durationAccumulator / Double(stats.ticks)
            stats.peakSampleDuration = max(stats.peakSampleDuration, snapshot.sampleDuration)
            stats.overheadFraction = stats.averageSampleDuration / max(0.001, interval)
            lockStatistics = stats
            callback = _onUpdate
        }

        callback?(snapshot)
    }
}
