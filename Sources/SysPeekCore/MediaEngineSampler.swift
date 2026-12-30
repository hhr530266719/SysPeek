import Darwin
import Foundation

/// Power drawn by the SoC's non-3D blocks, read from IOReport.
///
/// ## Why this exists
///
/// `GPUSample.utilization` comes from `IOAccelerator.PerformanceStatistics`,
/// which measures the **3D pipe only**. Video decode never touches it — on
/// Apple Silicon it runs on a separate block (AppleAVD, exposed as `VDEC`).
/// That produced a genuinely confusing situation: playing an 8K AV1 video had
/// Chrome burning six cores in its software decoder while the GPU read 15 %,
/// and nothing in SysPeek could say why.
///
/// The `VDEC` energy counter settles it. Measured on an M1:
///
/// | state | VDEC energy over 10 s |
/// |---|---|
/// | idle | 0 mJ |
/// | hardware-decoding H.264 1080p | 53 mJ, reproducible across windows |
/// | Chrome software-decoding 8K AV1 | 0 mJ |
///
/// A decoder drawing nothing while the CPU is pegged is not a mystery, it is a
/// software decode.
///
/// ## Cost
///
/// `IOReportCreateSamples` walks every channel in the subscription. Reading all
/// 7,049 system channels costs **86 ms** per call, which would dwarf everything
/// else SysPeek does. Restricting the subscription to the 26 channels of
/// `PMP / Energy Counters` brings it to **1.65 ms**, and energy is a cumulative
/// counter, so it only needs reading every couple of seconds.
///
/// ## Availability
///
/// IOReport is private API, reached through `dlopen` with no headers. Note that
/// on macOS 26 it lives at `/usr/lib/libIOReport.dylib`, not in
/// PrivateFrameworks as older write-ups assume. The sampler degrades to
/// `available == false` if the library, group or channels are missing — Intel
/// Macs have no `PMP` group at all.
public final class MediaEngineSampler {
    private static let libraryPaths = [
        "/usr/lib/libIOReport.dylib",
        "libIOReport.dylib",
    ]

    // Ownership is spelled out rather than inferred. Getting this wrong is not
    // a leak, it is a segfault: `IOReportCopyAllChannels` and `CreateSamples`
    // follow the Core Foundation "Create" rule and hand back +1, while the
    // CFArray accessors inside them return +0. Treating the former as +0 leaves
    // the sample dictionaries dangling; treating the latter as +1 over-releases
    // the channel descriptions.
    private typealias CopyAllChannelsFn =
        @convention(c) (UInt64, UnsafeRawPointer?) -> Unmanaged<CFDictionary>?
    private typealias CreateSubscriptionFn =
        @convention(c) (UnsafeRawPointer?, CFDictionary?, UnsafeMutablePointer<CFMutableDictionary?>?, UInt64, UnsafeRawPointer?) -> UnsafeMutableRawPointer?
    private typealias CreateSamplesFn =
        @convention(c) (UnsafeMutableRawPointer?, CFDictionary?, UnsafeRawPointer?) -> Unmanaged<CFDictionary>?
    private typealias CreateSamplesDeltaFn =
        @convention(c) (CFDictionary?, CFDictionary?, UnsafeRawPointer?) -> Unmanaged<CFDictionary>?
    private typealias ChannelGetStringFn =
        @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    private typealias ChannelGetIntegerFn =
        @convention(c) (UnsafeMutableRawPointer?, Int32) -> Int64

    private let createSamples: CreateSamplesFn
    private let createSamplesDelta: CreateSamplesDeltaFn
    private let channelGroup: ChannelGetStringFn
    private let channelSubGroup: ChannelGetStringFn
    private let channelName: ChannelGetStringFn
    private let channelUnit: ChannelGetStringFn
    private let channelValue: ChannelGetIntegerFn

    /// Whether the decoder-traffic channel is actually *reporting*.
    ///
    /// Being listed is not the same as working: an M5 publishes the `AMC Stats`
    /// decoder channels, accepts a subscription to them, and then never emits
    /// them in a sample - verified while `VTDecoderXPCService` was confirmed
    /// busy decoding H.264. A permanent zero would read as "hardware decode is
    /// idle", the exact false negative this flag exists to prevent.
    ///
    /// So it starts false and is only raised once a decoder channel actually
    /// shows up in a sample. On an M1 that happens on the very first delta,
    /// idle or not - the channel is present and reports 0 - which is precisely
    /// the difference between "quiet" and "not wired up".
    private var decoderReporting = false

    private let subscription: UnsafeMutableRawPointer?
    /// Everything the subscription might reference is held for the sampler's
    /// lifetime, so nothing can be released out from under it.
    private let allChannels: CFDictionary?
    private let subscribedChannels: CFMutableDictionary?

    private var previous: CFDictionary?
    private var previousTimestamp: UInt64 = 0
    private var cached = MediaEngineSample()

    /// Whether the machine actually publishes a wattage counter (unit `mJ`).
    /// An M5 only lists `events` channels in `PMP / Energy`, which never carry
    /// energy and are ignored by `update`; on such a machine the sampler can
    /// never report GPU/decoder wattage.
    private var hasUsableEnergyCounter = false
    /// Consecutive deltas that contained no decoder-traffic channel.
    private var probeMisses = 0
    /// Start of the current back-off window, 0 when actively sampling.
    private var dormantSince: UInt64 = 0
    /// How long to stay dormant after concluding the channels never report.
    /// `IOReportCreateSamples` on an M5 costs ~10 ms even for five subscribed
    /// channels, so polling forever for counters that never appear would burn
    /// roughly half a percent of a core for nothing. A slow re-probe keeps the
    /// door open should a future OS start emitting them.
    private let dormantPeriod: TimeInterval = 60.0
    /// Number of deltas with nothing usable before backing off.
    private let missesBeforeDormant = 2

    /// Energy counters are cumulative, so the reading is an average over the
    /// interval between two reads. Two seconds keeps that average meaningful
    /// without paying the 1.65 ms sample cost on every tick.
    public var refreshInterval: TimeInterval = 2.0

    public init() {
        guard let handle = Self.libraryPaths.compactMap({ dlopen($0, RTLD_NOW) }).first else {
            createSamples = { _, _, _ in nil }
            createSamplesDelta = { _, _, _ in nil }
            channelGroup = { _ in nil }
            channelSubGroup = { _ in nil }
            channelName = { _ in nil }
            channelUnit = { _ in nil }
            channelValue = { _, _ in 0 }
            decoderReporting = false
            subscription = nil
            allChannels = nil
            subscribedChannels = nil
            return
        }

        func load<T>(_ name: String, _ type: T.Type) -> T? {
            dlsym(handle, name).map { unsafeBitCast($0, to: T.self) }
        }

        guard let copyAll = load("IOReportCopyAllChannels", CopyAllChannelsFn.self),
              let makeSubscription = load("IOReportCreateSubscription", CreateSubscriptionFn.self),
              let samples = load("IOReportCreateSamples", CreateSamplesFn.self),
              let delta = load("IOReportCreateSamplesDelta", CreateSamplesDeltaFn.self),
              let group = load("IOReportChannelGetGroup", ChannelGetStringFn.self),
              let subGroup = load("IOReportChannelGetSubGroup", ChannelGetStringFn.self),
              let name = load("IOReportChannelGetChannelName", ChannelGetStringFn.self),
              let unit = load("IOReportChannelGetUnitLabel", ChannelGetStringFn.self),
              let value = load("IOReportSimpleGetIntegerValue", ChannelGetIntegerFn.self),
              let copied = copyAll(0, nil)
        else {
            createSamples = { _, _, _ in nil }
            createSamplesDelta = { _, _, _ in nil }
            channelGroup = { _ in nil }
            channelSubGroup = { _ in nil }
            channelName = { _ in nil }
            channelUnit = { _ in nil }
            channelValue = { _, _ in 0 }
            decoderReporting = false
            subscription = nil
            allChannels = nil
            subscribedChannels = nil
            return
        }

        createSamples = samples
        createSamplesDelta = delta
        channelGroup = group
        channelSubGroup = subGroup
        channelName = name
        channelUnit = unit
        channelValue = value

        // +1 from the Create rule; kept alive by the sampler as `allChannels`.
        let dictionary = copied.takeRetainedValue()
        allChannels = dictionary

        // Subscribe to a dozen channels, not seven thousand: sampling the full
        // set costs 86 ms, this costs well under a millisecond.
        let filtered = NSMutableDictionary()
        let selection = Self.selectChannels(
            from: dictionary, group: group, subGroup: subGroup, name: name, unit: unit
        )
        hasUsableEnergyCounter = selection.hasUsableEnergy
        filtered["IOReportChannels"] = selection.channels

        var subbed: CFMutableDictionary?
        // Deliberately never released: one object per process, and
        // `IOReportSubscriptionRef` has no documented teardown.
        subscription = makeSubscription(nil, filtered as CFDictionary, &subbed, 0, nil)
        subscribedChannels = subbed
    }

    /// The blocks worth watching, matched by family rather than exact name.
    ///
    /// Apple renamed these between SoC generations, which is the same trap the
    /// temperature sensors have:
    ///
    /// | | M1 | M5 |
    /// |---|---|---|
    /// | energy subgroup | `PMP / Energy Counters` | `PMP / Energy` |
    /// | GPU block | `GPU` | `AGX` |
    /// | decoder block | `VDEC` | `AVD` |
    /// | decoder energy counter | present | absent |
    ///
    /// `AVE` is the video encoder. Note that a name matching nothing is not
    /// fatal: the byte-traffic indicator below survives on both, and the
    /// decoder wattage simply stays 0 where the counter does not exist.
    private static let wantedEnergyBlocks: Set<String> = ["VDEC", "AVD", "AVE", "GPU", "AGX"]

    /// `AMC Stats / Perf Counters` reports the decoder's memory traffic, and it
    /// is the one signal with real contrast: 0 B/s idle against gigabytes per
    /// second working.
    private static func isDecoderTraffic(_ name: String) -> Bool {
        name.hasPrefix("VDEC") || name.hasPrefix("AVD")
    }

    private static func selectChannels(
        from dictionary: CFDictionary,
        group: ChannelGetStringFn,
        subGroup: ChannelGetStringFn,
        name: ChannelGetStringFn,
        unit: ChannelGetStringFn
    ) -> (channels: [Any], hasUsableEnergy: Bool) {
        guard let raw = CFDictionaryGetValue(
            dictionary, Unmanaged.passUnretained("IOReportChannels" as CFString).toOpaque()
        ) else { return ([], false) }

        func string(_ pointer: UnsafeMutableRawPointer?) -> String {
            guard let pointer else { return "" }
            return Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
        }

        // +0: the array is owned by `dictionary`, which the sampler retains.
        let array = Unmanaged<CFArray>.fromOpaque(raw).takeUnretainedValue()
        var selected = [Any]()
        var hasUsableEnergy = false
        for index in 0..<CFArrayGetCount(array) {
            guard let pointer = CFArrayGetValueAtIndex(array, index) else { continue }
            let channel = UnsafeMutableRawPointer(mutating: pointer)
            let groupName = string(group(channel))
            let subGroupName = string(subGroup(channel))
            let channelName = string(name(channel))

            var wanted = false
            if groupName == "PMP", subGroupName.hasPrefix("Energy") {
                wanted = wantedEnergyBlocks.contains(channelName)
                // Only `mJ` channels are watts; the `events` counters some
                // generations publish always read 0 and are ignored by `update`.
                if wanted, string(unit(channel)) == "mJ" {
                    hasUsableEnergy = true
                }
            } else if groupName == "AMC Stats", subGroupName == "Perf Counters" {
                wanted = isDecoderTraffic(channelName)
            }
            guard wanted else { continue }
            // +0 as well; `NSMutableDictionary` retains it on insertion.
            selected.append(Unmanaged<CFDictionary>.fromOpaque(channel).takeUnretainedValue())
        }
        return (selected, hasUsableEnergy)
    }

    public func sample() -> MediaEngineSample {
        let now = MachClock.now()
        // Throttle only once there is a reading to serve from cache. Gating the
        // first two reads by the interval would leave a one-shot invocation
        // with no data at all, because the CLI's warmup (0.35 s) is shorter
        // than the refresh interval -- the same trap the thermal cache has.
        if cached.available, previousTimestamp != 0,
           machDeltaToSeconds(counterDelta(now, previousTimestamp)) < refreshInterval {
            return cached
        }
        // Backed off: serve the last reading and only re-probe occasionally.
        if dormantSince != 0 {
            if machDeltaToSeconds(counterDelta(now, dormantSince)) < dormantPeriod {
                return cached
            }
            // Re-arm the window now: if this probe fails or yields nothing,
            // the next one waits another full period instead of retrying every
            // refresh interval.
            dormantSince = now
        }

        // The energy delta needs a minimum averaging window. If the baseline is
        // younger than that, return the cache without consuming the baseline:
        // resetting the timestamp every call made sampling every <100 ms
        // permanently report `available == false` and pay the IOReport cost on
        // every frame.
        if previous != nil, previousTimestamp != 0,
           machDeltaToSeconds(counterDelta(now, previousTimestamp)) <= 0.1 {
            return cached
        }

        guard let subscription,
              let current = createSamples(subscription, subscribedChannels, nil) else {
            return cached
        }
        let sample = current.takeRetainedValue()
        let last = previous
        let lastTimestamp = previousTimestamp
        previous = sample
        previousTimestamp = now

        guard let last, lastTimestamp != 0, lastTimestamp != now,
              let rawDelta = createSamplesDelta(last, sample, nil)
        else { return cached }
        let delta = rawDelta.takeRetainedValue()

        let elapsed = machDeltaToSeconds(counterDelta(now, lastTimestamp))
        guard elapsed > 0.1 else { return cached }

        var result = MediaEngineSample()
        result.available = true
        let sawDecoder = update(&result, from: delta, elapsed: elapsed)
        if sawDecoder {
            decoderReporting = true
            probeMisses = 0
            dormantSince = 0
        } else if !hasUsableEnergyCounter {
            // No decoder traffic and no wattage counter on this machine: the
            // subscription can never produce anything beyond "不可读", so stop
            // paying for it every couple of seconds.
            probeMisses += 1
            if probeMisses >= missesBeforeDormant {
                dormantSince = now
            }
        }
        result.decoderReporting = decoderReporting

        cached = result
        return result
    }

    /// Energy counters arrive in millijoules and traffic counters in bytes;
    /// dividing each by the elapsed interval turns them into watts and bytes
    /// per second.
    @discardableResult
    private func update(_ result: inout MediaEngineSample, from delta: CFDictionary, elapsed: Double) -> Bool {
        guard let raw = CFDictionaryGetValue(
            delta, Unmanaged.passUnretained("IOReportChannels" as CFString).toOpaque()
        ) else { return false }

        func string(_ pointer: UnsafeMutableRawPointer?) -> String {
            guard let pointer else { return "" }
            return Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
        }

        var decoderBytes = 0.0
        var sawDecoderChannel = false
        let array = Unmanaged<CFArray>.fromOpaque(raw).takeUnretainedValue()

        for index in 0..<CFArrayGetCount(array) {
            guard let pointer = CFArrayGetValueAtIndex(array, index) else { continue }
            let channel = UnsafeMutableRawPointer(mutating: pointer)
            let block = string(channelGroup(channel))
            let section = string(channelSubGroup(channel))
            let label = string(channelName(channel))
            let value = Double(channelValue(channel, 0))
            let unitLabel = string(channelUnit(channel))

            // Not every channel in an "Energy" subgroup is an energy counter.
            // On an M5 they read `events` and always report 0; dividing those
            // by 1000 produced a wattage of -2.5e16.
            if block == "PMP", section.hasPrefix("Energy"), unitLabel == "mJ" {
                // VDEC (M1) or AVD (M5) is the decoder, AVE the encoder; either
                // one working means the media engine is on.
                switch label {
                case "VDEC", "AVD": result.decoderWatts = value / 1000 / elapsed
                case "AVE": result.encoderWatts = value / 1000 / elapsed
                case "GPU", "AGX": result.gpuWatts = value / 1000 / elapsed
                default: break
                }
            } else if block == "AMC Stats", section == "Perf Counters",
                      Self.isDecoderTraffic(label) {
                sawDecoderChannel = true
                decoderBytes += value
            }
        }

        result.decoderBytesPerSecond = decoderBytes / elapsed
        result.sampleWindow = elapsed
        return sawDecoderChannel
    }
}
