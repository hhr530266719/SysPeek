import Darwin
import Foundation
import IOKit

/// Disk capacity (BSD) and throughput (IOKit) sampling.
///
/// The IOKit half caches `io_registry_entry_t` handles for every
/// `IOBlockStorageDriver` instead of re-enumerating the registry each tick.
/// Registry enumeration is the expensive part; reading a property off a cached
/// handle is cheap. Handles are re-scanned on a slow timer and whenever every
/// read fails (which is how an ejected disk shows up).
public final class DiskSampler {
    private struct IOCounters {
        var read: UInt64
        var write: UInt64
        var readOps: UInt64
        var writeOps: UInt64
    }

    private var handles = [io_registry_entry_t]()
    private var lastHandleIDs: [UInt64] = []
    private var previousIO: IOCounters?
    private var lastTimestamp: UInt64 = 0
    private var ticksSinceRescan = 0
    private let rescanInterval = 30
    private var volumeCache: [VolumeSample] = []
    private var ticksSinceVolumeScan = 0
    private let volumeScanInterval = 10

    public init() {}

    deinit {
        releaseHandles()
    }

    public func sample() -> DiskSample {
        let now = MachClock.now()
        let wall = lastTimestamp == 0 ? 0 : machDeltaToSeconds(counterDelta(now, lastTimestamp))
        lastTimestamp = now

        var result = DiskSample()
        result.volumes = volumes()

        if let io = readIOCounters() {
            result.totalReadBytes = io.read
            result.totalWriteBytes = io.write
            if wall > 0, let last = previousIO {
                result.readBytesPerSecond = Double(counterDelta(io.read, last.read)) / wall
                result.writeBytesPerSecond = Double(counterDelta(io.write, last.write)) / wall
                result.readOpsPerSecond = Double(counterDelta(io.readOps, last.readOps)) / wall
                result.writeOpsPerSecond = Double(counterDelta(io.writeOps, last.writeOps)) / wall
            }
            previousIO = io
        }

        return result
    }

    // MARK: - Volumes

    private func volumes() -> [VolumeSample] {
        ticksSinceVolumeScan += 1
        if ticksSinceVolumeScan < volumeScanInterval, !volumeCache.isEmpty {
            return volumeCache
        }
        ticksSinceVolumeScan = 0

        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&mounts, MNT_NOWAIT)
        guard count > 0, let mounts else { return volumeCache.isEmpty ? [] : volumeCache }

        var seenDevices = Set<String>()
        var result = [VolumeSample]()
        result.reserveCapacity(Int(count))

        for index in 0..<Int(count) {
            let entry = mounts[index]
            let fileSystem = string(from: entry.f_fstypename)
            guard !fileSystem.isEmpty else { continue }
            if fileSystem == "devfs" || fileSystem == "autofs" || fileSystem == "map" { continue }

            // Only user-browsable local volumes: this drops the sealed system
            // volume, `/System/Volumes/*`, `/Volumes/Recovery`, the App's own
            // nullfs wrapper mounts and network shares (nfs/smbfs/afp).
            let flags = entry.f_flags
            if flags & UInt32(MNT_DONTBROWSE) != 0 { continue }
            if flags & UInt32(MNT_LOCAL) == 0 { continue }

            let mountPoint = string(from: entry.f_mntonname)
            if mountPoint.hasPrefix("/System/Volumes/") && mountPoint != "/System/Volumes/Data" { continue }
            guard entry.f_blocks > 0 else { continue }

            let device = string(from: entry.f_mntfromname)
            if !device.isEmpty {
                if seenDevices.contains(device) { continue }
                seenDevices.insert(device)
            }

            let blockSize = UInt64(entry.f_bsize)
            var volume = VolumeSample()
            volume.mountPoint = mountPoint
            volume.fileSystem = fileSystem
            volume.total = entry.f_blocks * blockSize
            volume.free = entry.f_bavail * blockSize
            volume.used = volume.total > volume.free ? volume.total - volume.free : 0
            volume.usedFraction = volume.total == 0 ? 0 : Double(volume.used) / Double(volume.total)
            volume.isRemovable = (entry.f_flags & UInt32(MNT_REMOVABLE)) != 0
            volume.name = mountPoint == "/" ? "Macintosh HD" : (mountPoint as NSString).lastPathComponent
            result.append(volume)
        }

        result.sort { $0.total > $1.total }
        volumeCache = result
        return result
    }

    private func string<T>(from tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return "" }
            return String(cString: base)
        }
    }

    // MARK: - IOKit throughput

    private func readIOCounters() -> IOCounters? {
        ticksSinceRescan += 1
        if handles.isEmpty || ticksSinceRescan >= rescanInterval {
            ticksSinceRescan = 0
            rescan()
        }

        var totals = IOCounters(read: 0, write: 0, readOps: 0, writeOps: 0)
        var matched = 0

        for handle in handles {
            guard let statistics = property(handle, "Statistics") as? [String: Any] else { continue }
            matched += 1
            totals.read += number(statistics["Bytes (Read)"])
            totals.write += number(statistics["Bytes (Write)"])
            totals.readOps += number(statistics["Operations (Read)"])
            totals.writeOps += number(statistics["Operations (Write)"])
        }

        // Every cached handle went stale (disk ejected / controller reset).
        if matched == 0 && !handles.isEmpty {
            rescan()
            return nil
        }
        return totals
    }

    private func rescan() {
        releaseHandles()
        guard let matching = IOServiceMatching("IOBlockStorageDriver") else { return }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return
        }
        defer { IOObjectRelease(iterator) }

        var ids = [UInt64]()
        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            handles.append(entry)
            var registryID: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(entry, &registryID) == KERN_SUCCESS {
                ids.append(registryID)
            }
            entry = IOIteratorNext(iterator)
        }

        // A drive was added or removed: the old sum no longer describes the
        // same set of counters, so rebuild the baseline instead of attributing
        // a new disk's lifetime totals to one sampling interval.
        ids.sort()
        if ids != lastHandleIDs {
            lastHandleIDs = ids
            previousIO = nil
        }
    }

    private func releaseHandles() {
        for handle in handles { IOObjectRelease(handle) }
        handles.removeAll(keepingCapacity: true)
    }

    private func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
    }

    private func number(_ value: Any?) -> UInt64 {
        (value as? NSNumber)?.uint64Value ?? 0
    }
}
