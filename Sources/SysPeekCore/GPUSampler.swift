import Foundation
import IOKit

/// GPU utilisation from the `IOAccelerator` `PerformanceStatistics` dictionary.
///
/// On Apple Silicon there are several `IOAccelerator` instances in the registry
/// (Metal, GL renderers, and the real AGX accelerator). Only the real one
/// publishes `Device Utilization %`, so that key doubles as the filter.
public final class GPUSampler {
    private var handles = [io_registry_entry_t]()
    private var ticksSinceRescan = 0
    private let rescanInterval = 20
    private var cachedName = ""

    public init() {}

    deinit {
        releaseHandles()
    }

    public func sample() -> GPUSample {
        var result = GPUSample()

        ticksSinceRescan += 1
        if handles.isEmpty || ticksSinceRescan >= rescanInterval {
            ticksSinceRescan = 0
            rescan()
        }

        for handle in handles {
            guard let statistics = ioProperty(handle, "PerformanceStatistics") as? [String: Any],
                  let deviceUtilization = (statistics["Device Utilization %"] as? NSNumber)?.doubleValue
            else { continue }

            result.available = true
            result.utilization = clamp01(deviceUtilization / 100)
            result.rendererUtilization = clamp01(
                (statistics["Renderer Utilization %"] as? NSNumber)?.doubleValue ?? 0
            ) / 100
            result.tilerUtilization = clamp01(
                (statistics["Tiler Utilization %"] as? NSNumber)?.doubleValue ?? 0
            ) / 100
            result.memoryInUse = (statistics["In use system memory"] as? NSNumber)?.uint64Value ?? 0

            if cachedName.isEmpty {
                cachedName = ioString(handle, "model") ?? ioEntryName(handle)
            }
            result.name = cachedName
            return result
        }

        // No accelerator answered — force a fresh enumeration next tick.
        if !handles.isEmpty && ticksSinceRescan != 0 {
            ticksSinceRescan = rescanInterval
        }
        return result
    }

    private func rescan() {
        releaseHandles()
        guard let matching = IOServiceMatching("IOAccelerator") else { return }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return
        }
        defer { IOObjectRelease(iterator) }

        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            // Keep only the instances that actually publish utilisation.
            if ioProperty(entry, "PerformanceStatistics") != nil {
                handles.append(entry)
            } else {
                IOObjectRelease(entry)
            }
            entry = IOIteratorNext(iterator)
        }
    }

    private func releaseHandles() {
        for handle in handles { IOObjectRelease(handle) }
        handles.removeAll(keepingCapacity: true)
    }
}
