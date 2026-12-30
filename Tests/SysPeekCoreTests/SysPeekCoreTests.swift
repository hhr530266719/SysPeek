import XCTest
@testable import SysPeekCore

final class RingBufferTests: XCTestCase {
    func testUnderCapacityKeepsInsertionOrder() {
        var buffer = RingBuffer<Int>(capacity: 4)
        buffer.append(1)
        buffer.append(2)
        buffer.append(3)
        XCTAssertEqual(buffer.elements, [1, 2, 3])
        XCTAssertEqual(buffer.count, 3)
        XCTAssertEqual(buffer.last, 3)
    }

    func testWrappingDropsOldestFirst() {
        var buffer = RingBuffer<Int>(capacity: 3)
        for value in 1...5 { buffer.append(value) }
        XCTAssertEqual(buffer.elements, [3, 4, 5])
        XCTAssertEqual(buffer.count, 3)
        XCTAssertEqual(buffer.last, 5)
    }

    func testCapacityIsAtLeastOne() {
        let buffer = RingBuffer<Int>(capacity: 0)
        XCTAssertEqual(buffer.capacity, 1)
    }

    func testRemoveAllResetsOrder() {
        var buffer = RingBuffer<Int>(capacity: 2)
        buffer.append(1)
        buffer.append(2)
        buffer.removeAll()
        XCTAssertTrue(buffer.elements.isEmpty)
        buffer.append(9)
        XCTAssertEqual(buffer.elements, [9])
    }
}

final class CounterMathTests: XCTestCase {
    func testCounterDeltaClampsBackwards() {
        XCTAssertEqual(counterDelta(10, 4), 6)
        // A decrease means the process was replaced or the counter reset; the
        // only safe answer is "no information", i.e. zero.
        XCTAssertEqual(counterDelta(4, 10), 0)
    }

    func testWrappingDeltaHandlesA32BitWrap() {
        // 100 bytes before the 32-bit ceiling, then 50 after the wrap.
        let previous = UInt64(UInt32.max) - 100
        let current: UInt64 = 50
        XCTAssertEqual(NetworkSampler.wrappingDelta(current, previous), 151)
    }

    func testWrappingDeltaBehavesNormallyWhenIncreasing() {
        XCTAssertEqual(NetworkSampler.wrappingDelta(500, 200), 300)
        XCTAssertEqual(NetworkSampler.wrappingDelta(200, 200), 0)
    }

    func testClamp01() {
        XCTAssertEqual(clamp01(-1), 0)
        XCTAssertEqual(clamp01(0.5), 0.5)
        XCTAssertEqual(clamp01(2), 1)
        XCTAssertEqual(clamp01(.nan), 0)
    }

    func testWrappingTickDeltaUsesUInt32WrappingArithmetic() {
        XCTAssertEqual(wrappingTickDelta(105, 100), 5)
        XCTAssertEqual(wrappingTickDelta(4, UInt32.max - 5), 10)
        XCTAssertEqual(wrappingTickDelta(0, UInt32.max), 1)
    }

    func testWrappingDeltaTreatsSmallDecreaseAsReset() {
        XCTAssertEqual(NetworkSampler.wrappingDelta(1000, 5000), 0)
    }

    func testMemoryPressureSeverity() {
        XCTAssertEqual(Gauge.severity(forMemory: .normal), .good)
        XCTAssertEqual(Gauge.severity(forMemory: .warning), .high)
        XCTAssertEqual(Gauge.severity(forMemory: .critical), .critical)
        XCTAssertEqual(Gauge.severity(forMemory: .unknown), .good)
    }

    func testGPUPercentNormalisation() {
        XCTAssertEqual(GPUSampler.normalizePercent(71), 0.71, accuracy: 1e-9)
        XCTAssertEqual(GPUSampler.normalizePercent(100), 1.0, accuracy: 1e-9)
        XCTAssertEqual(GPUSampler.normalizePercent(250), 1.0, accuracy: 1e-9)
        XCTAssertEqual(GPUSampler.normalizePercent(-5), 0.0, accuracy: 1e-9)
        XCTAssertEqual(GPUSampler.normalizePercent(.nan), 0.0, accuracy: 1e-9)
    }
}

final class FormatTests: XCTestCase {
    func testBytes() {
        XCTAssertEqual(Format.bytes(UInt64(0)), "0 B")
        XCTAssertEqual(Format.bytes(UInt64(512)), "512 B")
        XCTAssertEqual(Format.bytes(UInt64(1024)), "1.0 KB")
        XCTAssertEqual(Format.bytes(UInt64(1024 * 1024 * 3 / 2)), "1.5 MB")
        XCTAssertEqual(Format.bytes(UInt64(1024 * 1024 * 1024 * 2)), "2.0 GB")
    }

    func testRateSuppressesNoiseFloor() {
        XCTAssertEqual(Format.rate(0.1), "0 B/s")
        XCTAssertEqual(Format.rate(2048), "2.0 KB/s")
    }

    func testShortRate() {
        XCTAssertEqual(Format.shortRate(0), "0")
        XCTAssertEqual(Format.shortRate(1024), "1.0K")
        XCTAssertEqual(Format.shortRate(1024 * 1024 * 5), "5.0M")
    }

    func testPercent() {
        XCTAssertEqual(Format.percent(0.1234, decimals: 1), "12.3%")
        XCTAssertEqual(Format.percent(0.5), "50%")
    }

    func testBarClampsAndFillsProportionally() {
        XCTAssertEqual(Format.bar(0, width: 4), "░░░░")
        XCTAssertEqual(Format.bar(1, width: 4), "████")
        XCTAssertEqual(Format.bar(0.5, width: 4), "██░░")
        XCTAssertEqual(Format.bar(5, width: 4), "████")
    }

    func testMinutesFormatting() {
        XCTAssertEqual(Format.minutes(nil), "—")
        XCTAssertEqual(Format.minutes(0), "—")
        XCTAssertEqual(Format.minutes(45), "45 分钟")
        XCTAssertEqual(Format.minutes(90), "1 小时 30 分")
    }

    func testBytesPromoteUnitAfterRounding() {
        XCTAssertEqual(Format.bytes(UInt64(1024 * 1024 - 1)), "1.0 MB")
        XCTAssertEqual(Format.bytes(99.96 * 1024), "100 KB")
        XCTAssertEqual(Format.bytes(UInt64(1023)), "1023 B")
        XCTAssertEqual(Format.bytes(Double.nan), "0 B")
        XCTAssertEqual(Format.bytes(Double.infinity), "0 B")
    }

    func testShortRateBoundaries() {
        XCTAssertEqual(Format.shortRate(999.4), "999B")
        XCTAssertEqual(Format.shortRate(999.5), "1.0K")
        XCTAssertEqual(Format.shortRate(999.4 * 1024), "999K")
        XCTAssertEqual(Format.shortRate(999.6 * 1024), "1.0M")
        XCTAssertEqual(Format.shortRate(1023.4 * 1024), "1.0M")
        XCTAssertEqual(Format.shortRate(999.6 * 1024 * 1024), "1.0G")
        XCTAssertEqual(Format.shortRate(999.6 * 1024 * 1024 * 1024), "1.0T")
        XCTAssertEqual(Format.shortRate(999.6 * 1024 * 1024 * 1024 * 1024), "1.0P")
        XCTAssertEqual(Format.shortRate(1024 * 1024 * 1024), "1.0G")
        XCTAssertEqual(Format.shortRate(.nan), "0")
        XCTAssertEqual(Format.shortRate(.infinity), "0")
    }

    func testNonFiniteAndDegenerateInputs() {
        XCTAssertEqual(Format.percent(.nan), "—")
        XCTAssertEqual(Format.watts(.infinity), "—")
        XCTAssertEqual(Format.celsius(.nan), "—")
        XCTAssertEqual(Format.celsius(nil), "—")
        XCTAssertEqual(Format.rate(.nan), "0 B/s")
        XCTAssertEqual(Format.uptime(.nan), "—")
        XCTAssertEqual(Format.uptime(-1), "—")
        XCTAssertEqual(Format.bar(0.5, width: 0), "")
    }

    func testUptimeFormatting() {
        XCTAssertEqual(Format.uptime(90), "1分")
        XCTAssertEqual(Format.uptime(3 * 3600 + 120), "3小时 2分")
        XCTAssertEqual(Format.uptime(2 * 86_400 + 5 * 3600), "2天 5小时")
    }
}

final class SMCDecodeTests: XCTestCase {
    // The SMC uses big-endian byte-oriented types but stores `flt ` in host
    // order. Getting this wrong turns a 1193 RPM fan reading into 5e+25, which
    // is exactly the bug these tests pin down.

    func testSP78IsSignedFixedPoint() {
        // 0x30 0x00 -> 48.0
        XCTAssertEqual(SMCClient.decode(type: "sp78", bytes: [0x30, 0x00]), 48.0)
        // Negative temperatures must survive.
        XCTAssertEqual(SMCClient.decode(type: "sp78", bytes: [0xFF, 0x00]), -1.0)
    }

    func testFPE2IsUnsignedFixedPoint() {
        // 0x12 0xC0 = 4800 / 4 = 1200 RPM
        XCTAssertEqual(SMCClient.decode(type: "fpe2", bytes: [0x12, 0xC0]), 1200.0)
    }

    func testFloatIsHostEndian() {
        // 1193.7f encodes as 0x4495346A; SMC hands back the little-endian bytes.
        let value = SMCClient.decode(type: "flt ", bytes: [0x6a, 0x34, 0x95, 0x44])
        XCTAssertNotNil(value)
        XCTAssertEqual(value!, 1193.7, accuracy: 0.1)
    }

    func testUnsignedTypesAndTrailingSpace() {
        XCTAssertEqual(SMCClient.decode(type: "ui8 ", bytes: [0x01]), 1)
        XCTAssertEqual(SMCClient.decode(type: "ui16", bytes: [0x12, 0x34]), 0x1234)
        XCTAssertEqual(SMCClient.decode(type: "ui32", bytes: [0x00, 0x00, 0x06, 0x62]), 1634)
    }

    func testUnknownAndTruncatedPayloadsReturnNil() {
        XCTAssertNil(SMCClient.decode(type: "zzzz", bytes: [1, 2, 3, 4]))
        XCTAssertNil(SMCClient.decode(type: "sp78", bytes: [0x30]))
        XCTAssertNil(SMCClient.decode(type: "flt ", bytes: [0x00]))
    }

    func testSigned16IsSigned() {
        XCTAssertEqual(SMCClient.decode(type: "si16", bytes: [0xFF, 0xF6]), -10)
        XCTAssertEqual(SMCClient.decode(type: "si16", bytes: [0x00, 0x0A]), 10)
        XCTAssertNil(SMCClient.decode(type: "si16", bytes: [0x01]))
    }
}

final class ThermalSamplingTests: XCTestCase {
    func testStridedSamplesIncludeEndpoints() {
        let items = Array(0..<100)
        XCTAssertEqual(HIDTemperatureReader.strided(items, limit: 4), [0, 33, 66, 99])
        XCTAssertEqual(HIDTemperatureReader.strided(items, limit: 1), [50])
        XCTAssertEqual(HIDTemperatureReader.strided([1, 2, 3], limit: 5), [1, 2, 3])
        XCTAssertEqual(HIDTemperatureReader.strided(items, limit: 0), items)
    }
}

final class ScopeTests: XCTestCase {
    func testMinimalScopeTouchesOnlyCheapSamplers() {
        let scope = SamplingScope.minimal
        XCTAssertFalse(scope.processes)
        XCTAssertFalse(scope.perCore)
        XCTAssertFalse(scope.network)
        XCTAssertFalse(scope.disk)
        XCTAssertFalse(scope.battery)
        XCTAssertFalse(scope.thermal)
        XCTAssertFalse(scope.gpu)
    }

    func testFullScopeEnablesEverything() {
        let scope = SamplingScope.full
        XCTAssertTrue(scope.processes)
        XCTAssertTrue(scope.perCore)
        XCTAssertTrue(scope.network)
        XCTAssertTrue(scope.disk)
        XCTAssertTrue(scope.battery)
        XCTAssertTrue(scope.thermal)
        XCTAssertTrue(scope.gpu)
    }
}

final class GaugeTests: XCTestCase {
    // Regression tests for the battery bar that shipped as a nearly-empty red
    // bar on a full battery: the fill width and the colour lookup were both fed
    // the complement of the charge.

    func testChargeIsNotInverted() {
        // 88 % battery must read as "good", i.e. green and nearly full.
        XCTAssertEqual(Gauge.severity(forCharge: 0.88), .good)
        XCTAssertEqual(Gauge.severity(forCharge: 1.0), .good)
        // And it must be the *charge* that is measured, not 1 - charge.
        XCTAssertNotEqual(Gauge.severity(forCharge: 0.88), Gauge.severity(forUsage: 0.88))
    }

    func testChargeBands() {
        XCTAssertEqual(Gauge.severity(forCharge: 0.05), .critical)
        XCTAssertEqual(Gauge.severity(forCharge: 0.10), .critical)
        XCTAssertEqual(Gauge.severity(forCharge: 0.20), .high)
        XCTAssertEqual(Gauge.severity(forCharge: 0.30), .elevated)
        XCTAssertEqual(Gauge.severity(forCharge: 0.50), .good)
    }

    func testUsageBandsAreTheOppositeMapping() {
        XCTAssertEqual(Gauge.severity(forUsage: 0.05), .good)
        XCTAssertEqual(Gauge.severity(forUsage: 0.50), .elevated)
        XCTAssertEqual(Gauge.severity(forUsage: 0.70), .high)
        XCTAssertEqual(Gauge.severity(forUsage: 0.95), .critical)
    }

    func testHealthBandsMatchAppleServiceThreshold() {
        // Apple calls a pack "service recommended" below 80 % of design capacity.
        XCTAssertEqual(Gauge.severity(forHealth: 0.85), .elevated)
        XCTAssertEqual(Gauge.severity(forHealth: 0.79), .high)
        XCTAssertEqual(Gauge.severity(forHealth: 0.95), .good)
    }

    func testSeverityClampsOutOfRangeInput() {
        XCTAssertEqual(Gauge.severity(forCharge: -1), .critical)
        XCTAssertEqual(Gauge.severity(forCharge: 2), .good)
        XCTAssertEqual(Gauge.severity(forUsage: -1), .good)
        XCTAssertEqual(Gauge.severity(forUsage: 2), .critical)
        XCTAssertEqual(Gauge.severity(forCharge: .nan), .critical)
    }
}

final class SensorClassificationTests: XCTestCase {
    // Apple renames thermal sensors between SoC generations, and the two-tier
    // rule exists so a machine like an M5 — which publishes no cluster sensors
    // at all — still reports a CPU temperature. These pin both generations.

    /// An M1-style sensor set.
    func testClusterFamiliesWinOverTheTdieFallback() {
        let names = [
            "pACC MTR Temp Sensor2",
            "eACC MTR Temp Sensor0",
            "SOC MTR Temp Sensor1",
            "PMU tdie3",
            "GPU MTR Temp Sensor1",
        ]
        let roles = HIDTemperatureReader.classify(names: names)
        XCTAssertEqual(roles[0], "cpu")
        XCTAssertEqual(roles[1], "cpu")
        XCTAssertEqual(roles[2], "cpu")
        // On an M1 the PMU die sensors are a different domain; folding them in
        // would both redefine "CPU temperature" and add 15 services to poll.
        XCTAssertNil(roles[3])
        XCTAssertEqual(roles[4], "gpu")
    }

    /// An M5-style sensor set: `PMU tdie*` / `PMU2 tdie*` and no cluster
    /// sensors. Without the fallback this machine reported no temperature at
    /// all, which is exactly the bug this rule was added for.
    func testTdieFallbackAppliesWhenNoClusterFamilyExists() {
        let names = [
            "PMU tdie1",
            "PMU2 tdie7",
            "PMU tcal",
            "PMU tdev1",
            "gas gauge battery",
        ]
        let roles = HIDTemperatureReader.classify(names: names)
        XCTAssertEqual(roles[0], "cpu")
        XCTAssertEqual(roles[1], "cpu")
        // A calibration reference that reads ~52 °C regardless of load.
        XCTAssertNil(roles[2])
        // "tdev" is a device sensor, not a die.
        XCTAssertNil(roles[3])
        XCTAssertEqual(roles[4], "battery")
    }

    func testUnrelatedServicesAreIgnored() {
        let names = ["ISP MTR Temp Sensor5", "ANE MTR Temp Sensor1", "PMU tcal", "NAND CH0 temp"]
        let roles = HIDTemperatureReader.classify(names: names)
        XCTAssertNil(roles[0])
        XCTAssertNil(roles[1])
        XCTAssertNil(roles[2])
        XCTAssertEqual(roles[3], "other")
    }

    func testClassificationIsPositionalAndTotal() {
        let names = ["GPU MTR Temp Sensor1", "unknown", "gas gauge battery"]
        let roles = HIDTemperatureReader.classify(names: names)
        XCTAssertEqual(roles.count, names.count)
        XCTAssertEqual(roles[0], "gpu")
        XCTAssertNil(roles[1])
        XCTAssertEqual(roles[2], "battery")
    }
}

final class CoreTopologyTests: XCTestCase {
    // The mapping was established by experiment, not by reading a header: four
    // threads pinned at `background` QoS light up CPUs 0-3 on an M1 (4E+4P) and
    // 0-5 on an M5 (6E+4P), while `userInteractive` threads light up 4-7 and
    // 6-9. These tests pin the resulting convention.

    func testEfficiencyBlockOccupiesTheLowIndices() {
        // M1: 4 efficiency + 4 performance.
        let classes = CoreTopology.classes(count: 8, efficiencyCores: 4, performanceCores: 4)
        XCTAssertEqual(classes, [.efficiency, .efficiency, .efficiency, .efficiency,
                                 .performance, .performance, .performance, .performance])
    }

    func testM5Layout() {
        // M5: 6 efficiency + 4 performance.
        let classes = CoreTopology.classes(count: 10, efficiencyCores: 6, performanceCores: 4)
        XCTAssertEqual(classes.filter { $0 == .efficiency }.count, 6)
        XCTAssertEqual(classes.filter { $0 == .performance }.count, 4)
        XCTAssertEqual(Array(classes.prefix(6)), Array(repeating: .efficiency, count: 6))
        XCTAssertEqual(Array(classes.suffix(4)), Array(repeating: .performance, count: 4))
    }

    func testDegradesToUnknownWhenCountsDoNotAddUp() {
        // Intel Macs report no performance levels at all, and a future layout
        // could break the assumption. Better to colour nothing than to colour
        // cores by a guess.
        XCTAssertEqual(CoreTopology.classes(count: 8, efficiencyCores: 0, performanceCores: 0),
                       Array(repeating: .unknown, count: 8))
        XCTAssertEqual(CoreTopology.classes(count: 8, efficiencyCores: 3, performanceCores: 4),
                       Array(repeating: .unknown, count: 8))
        XCTAssertEqual(CoreTopology.classes(count: 0, efficiencyCores: 4, performanceCores: 4), [])
    }

    func testGroupPutsPerformanceFirstAndKeepsOriginalIndices() {
        let classes = CoreTopology.classes(count: 8, efficiencyCores: 4, performanceCores: 4)
        let groups = CoreTopology.group(Array(0..<8), by: classes)

        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].coreClass, .performance)
        XCTAssertEqual(groups[1].coreClass, .efficiency)
        // Indices survive the reorder -- P0 is logical CPU 4, not 0.
        XCTAssertEqual(groups[0].items.map(\.index), [4, 5, 6, 7])
        XCTAssertEqual(groups[1].items.map(\.index), [0, 1, 2, 3])
        XCTAssertEqual(groups[0].items.map(\.value), [4, 5, 6, 7])
    }

    func testGroupRejectsMismatchedInput() {
        XCTAssertTrue(CoreTopology.group([1.0, 2.0], by: [.performance]).isEmpty)
    }

    func testUnknownMachinesProduceASingleGroup() {
        let groups = CoreTopology.group([0.1, 0.2, 0.3],
                                        by: Array(repeating: .unknown, count: 3))
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].coreClass, .unknown)
        XCTAssertEqual(groups[0].items.map(\.index), [0, 1, 2])
    }
}

final class MediaEngineTests: XCTestCase {
    func testDefaultsToUnavailable() {
        let sample = MediaEngineSample()
        XCTAssertFalse(sample.available)
        XCTAssertFalse(sample.isHardwareDecoding)
        XCTAssertEqual(sample.mediaEngineWatts, 0)
    }

    /// Measured on an M1: the decoder moves exactly 0 B/s idle and ~15 GB/s
    /// decoding 1080p H.264, so the threshold has five orders of magnitude of
    /// headroom and a short averaging window cannot trip it.
    func testHardwareDecodingIsDecidedByTrafficNotWattage() {
        var sample = MediaEngineSample()
        sample.available = true

        sample.decoderBytesPerSecond = 0
        XCTAssertFalse(sample.isHardwareDecoding)

        sample.decoderBytesPerSecond = 32 * 1024        // below the floor
        XCTAssertFalse(sample.isHardwareDecoding)

        sample.decoderBytesPerSecond = 15_000 * 1024 * 1024   // ~15 GB/s
        XCTAssertTrue(sample.isHardwareDecoding)

        // A tiny wattage must not be able to claim hardware decode on its own:
        // the AVE encoder idles at ~0.006 W, which is above any threshold low
        // enough to catch the decoder's genuine 0.005 W.
        sample.decoderBytesPerSecond = 0
        sample.encoderWatts = 0.02
        sample.decoderWatts = 0.01
        XCTAssertFalse(sample.isHardwareDecoding)
    }

    func testMediaEngineWattsSumsDecoderAndEncoder() {
        var sample = MediaEngineSample()
        sample.decoderWatts = 0.005
        sample.encoderWatts = 0.011
        XCTAssertEqual(sample.mediaEngineWatts, 0.016, accuracy: 1e-9)
    }

    func testScopeCanDisableMediaSampling() {
        XCTAssertFalse(SamplingScope.minimal.media)
        XCTAssertTrue(SamplingScope.full.media)
    }

    func testBaselineFlagsDefaultOff() {
        let scope = SamplingScope()
        XCTAssertFalse(scope.processBaseline)
        XCTAssertFalse(scope.perCoreBaseline)
        var custom = scope
        custom.processBaseline = true
        custom.perCoreBaseline = true
        XCTAssertTrue(custom.processBaseline)
        XCTAssertTrue(custom.perCoreBaseline)
    }
}

final class EngineConfigurationTests: XCTestCase {
    func testConfigurationClampsInvalidIntervals() {
        var configuration = MonitorEngine.Configuration()
        configuration.interval = 0
        XCTAssertEqual(MonitorEngine(configuration: configuration).configuration.interval, 0.05, accuracy: 1e-9)
        configuration.interval = -3
        XCTAssertEqual(MonitorEngine(configuration: configuration).configuration.interval, 0.05, accuracy: 1e-9)
        configuration.interval = .nan
        XCTAssertEqual(MonitorEngine(configuration: configuration).configuration.interval, 1.0, accuracy: 1e-9)
        configuration.interval = .infinity
        XCTAssertEqual(MonitorEngine(configuration: configuration).configuration.interval, 1.0, accuracy: 1e-9)
        configuration.leeway = -1
        XCTAssertEqual(MonitorEngine(configuration: configuration).configuration.leeway, 0.1, accuracy: 1e-9)
    }

    func testOnUpdateCanReenterEngineWithoutDeadlock() {
        var configuration = MonitorEngine.Configuration()
        configuration.scope = .minimal
        let engine = MonitorEngine(configuration: configuration)
        let lock = NSLock()
        var calls = 0
        var didReenter = false
        engine.onUpdate = { _ in
            lock.lock()
            calls += 1
            let shouldReenter = !didReenter
            if shouldReenter { didReenter = true }
            lock.unlock()
            if shouldReenter {
                // Must not trap on the serial queue or deadlock on the lock.
                _ = engine.sampleNow()
            }
        }
        _ = engine.sampleNow()
        lock.lock()
        let observed = calls
        lock.unlock()
        XCTAssertEqual(observed, 2)

        // updateScope's closure runs outside the engine lock, so reading state
        // from inside it must not deadlock either.
        engine.updateScope { scope in
            scope.perCore = true
            _ = engine.scope
        }
        XCTAssertTrue(engine.scope.perCore)
    }

    func testHistoryTimestampsStayParallel() {
        var configuration = MonitorEngine.Configuration()
        configuration.scope = .minimal
        configuration.historyCapacity = 2
        let engine = MonitorEngine(configuration: configuration)
        for _ in 0..<3 {
            _ = engine.sampleNow()
            Thread.sleep(forTimeInterval: 0.01)
        }
        let history = engine.history
        XCTAssertEqual(history.cpu.count, 2)
        XCTAssertEqual(history.timestamps.count, 2)
        XCTAssertEqual(history.memory.count, 2)
        XCTAssertEqual(history.networkDown.count, 2)
    }
}

final class EngineIntegrationTests: XCTestCase {
    /// These tests drive the real samplers against whatever machine they run
    /// on. Virtualised CI runners lack real SMC/HID sensors and IOReport
    /// channels, so the CI run disables only those two hardware-backed modules
    /// while still exercising CPU, memory, disk, network and process sampling.
    ///
    /// A full pass over a real machine: every sampler runs at least once, and
    /// the delta-based metrics have a baseline to divide by.
    func testSamplePassPopulatesEverySection() {
        var configuration = MonitorEngine.Configuration()
        var scope = SamplingScope.full
        if ProcessInfo.processInfo.environment["CI"] != nil {
            scope.thermal = false
            scope.media = false
        }
        configuration.scope = scope
        configuration.interval = 0.5

        let engine = MonitorEngine(configuration: configuration)
        engine.prime()
        Thread.sleep(forTimeInterval: 0.3)
        let snapshot = engine.sampleNow()

        XCTAssertGreaterThan(snapshot.cpu.coreCount, 0)
        XCTAssertEqual(snapshot.cpu.perCore.count, snapshot.cpu.coreCount)
        XCTAssertGreaterThan(snapshot.memory.total, 0)
        XCTAssertGreaterThan(snapshot.memory.used, 0)
        XCTAssertLessThanOrEqual(snapshot.memory.used, snapshot.memory.total)

        // Processes: totals must add up, and every reported process was read.
        XCTAssertGreaterThan(snapshot.processCount, 0)
        XCTAssertEqual(
            snapshot.processCount,
            snapshot.processReadableCount + snapshot.processRestrictedCount
        )
        XCTAssertLessThanOrEqual(snapshot.processes.count, snapshot.processReadableCount)
        XCTAssertTrue(snapshot.processes.allSatisfy { !$0.name.isEmpty })
        XCTAssertTrue(snapshot.processes.allSatisfy { $0.cpu >= 0 && $0.cpu.isFinite })

        // Sorted descending by the requested key.
        let cpus = snapshot.processes.map(\.cpu)
        XCTAssertEqual(cpus, cpus.sorted(by: >))

        // A sampling pass should be far cheaper than the interval it serves;
        // this is the property the whole design is built around. CI runners are
        // virtualised and cold, so they get a looser budget.
        let budget: TimeInterval = ProcessInfo.processInfo.environment["CI"] == nil ? 0.5 : 5.0
        XCTAssertLessThan(snapshot.sampleDuration, budget)
    }

    func testHistoryAccumulatesAndRespectsCapacity() {
        var configuration = MonitorEngine.Configuration()
        configuration.scope = .minimal
        configuration.historyCapacity = 3

        let engine = MonitorEngine(configuration: configuration)
        for _ in 0..<5 {
            engine.sampleNow()
            Thread.sleep(forTimeInterval: 0.05)
        }

        let history = engine.history
        XCTAssertEqual(history.cpu.count, 3)
        XCTAssertEqual(history.memory.count, 3)
        XCTAssertEqual(engine.statistics.ticks, 5)
        XCTAssertGreaterThan(engine.statistics.averageSampleDuration, 0)
    }

    func testUpdateScopeChangesWhatIsCollected() {
        var configuration = MonitorEngine.Configuration()
        configuration.scope = .minimal
        let engine = MonitorEngine(configuration: configuration)
        engine.prime()

        engine.updateScope { $0.processes = true; $0.topProcessCount = 2 }
        let snapshot = engine.sampleNow()
        XCTAssertEqual(snapshot.processes.count, 2)

        engine.updateScope { $0.processes = false }
        XCTAssertFalse(engine.scope.processes)
    }
}
