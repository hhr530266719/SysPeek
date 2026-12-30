import Foundation
import IOKit

/// GPU utilisation from the `IOAccelerator` `PerformanceStatistics` dictionary.
///
/// On Apple Silicon there are several `IOAccelerator` instances in the registry
/// (Metal, GL renderers, and the real AGX accelerator). Only the real one
/// publishes `Device Utilization %`, so that key doubles as the filter.
public final class GPUSampler {
    private var handles = [io_registry_entry_t]()
    private var names: [io_registry_entry_t: String] = [:]
    private var ticksSinceRescan = 20
    private let rescanInterval = 20

    public init() {}

    deinit {
        releaseHandles()
    }

    public func sample() -> GPUSample {
        let result = GPUSample()

        ticksSinceRescan += 1
        if ticksSinceRescan >= rescanInterval {
            ticksSinceRescan = 0
            rescan()
        }

        var best: GPUSample?
        for handle in handles {
            guard let statistics = ioProperty(handle, "PerformanceStatistics") as? [String: Any],
                  let deviceUtilization = (statistics["Device Utilization %"] as? NSNumber)?.doubleValue
            else { continue }

            var candidate = GPUSample()
            candidate.available = true
            candidate.utilization = Self.normalizePercent(deviceUtilization)
            candidate.rendererUtilization = Self.normalizePercent(
                (statistics["Renderer Utilization %"] as? NSNumber)?.doubleValue ?? 0
            )
            candidate.tilerUtilization = Self.normalizePercent(
                (statistics["Tiler Utilization %"] as? NSNumber)?.doubleValue ?? 0
            )
            candidate.memoryInUse = (statistics["In use system memory"] as? NSNumber)?.uint64Value ?? 0
            let name: String
            if let cached = names[handle] {
                name = cached
            } else {
                let resolved = ioString(handle, "model") ?? ioEntryName(handle)
                names[handle] = resolved
                name = resolved
            }
            candidate.name = name

            // Multiple accelerators (Intel iGPU + dGPU, or an eGPU): report the
            // busiest one instead of whichever comes first in registry order.
            if best == nil || candidate.utilization > best!.utilization {
                best = candidate
            }
        }

        if let best {
            return best
        }

        // No accelerator answered — force a fresh enumeration next tick.
        if !handles.isEmpty {
            ticksSinceRescan = rescanInterval
        }
        return result
    }

    /// Raw `PerformanceStatistics` values are percentages in 0...100. Divide
    /// first, clamp second — clamping first turns every non-zero value into 1%.
    static func normalizePercent(_ raw: Double) -> Double {
        clamp01(raw / 100)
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
        names.removeAll(keepingCapacity: true)
    }
}
