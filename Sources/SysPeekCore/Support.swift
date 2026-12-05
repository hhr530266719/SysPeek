import Darwin
import Foundation
import os

// MARK: - Mach clock

/// Drift-free monotonic clock built on `mach_absolute_time`.
///
/// `mach_absolute_time` is the cheapest monotonic clock available on Darwin — it
/// is a read of an unadjusted counter, with no syscall and no timespec
/// conversion. All sampling deltas in SysPeek are expressed in these units and
/// converted once, using a cached timebase, so the hot path never divides.
public enum MachClock {
    /// nanoseconds-per-tick. Computed once; `mach_timebase_info` is not free.
    public static let timebase: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom != 0 else { return 1 }
        return Double(info.numer) / Double(info.denom)
    }()

    @inline(__always)
    public static func now() -> UInt64 { mach_absolute_time() }
}

/// Converts a Mach absolute-time delta into seconds.
@inline(__always)
public func machDeltaToSeconds(_ delta: UInt64) -> Double {
    Double(delta) * MachClock.timebase / 1_000_000_000.0
}

// MARK: - sysctl helpers

/// Reads a fixed-width integer from `sysctlbyname`. Used only during setup,
/// never per-sample, so the stack copy is irrelevant.
@inline(__always)
func sysctlInt64(_ name: String) -> Int64? {
    var value: Int64 = 0
    var size = MemoryLayout<Int64>.size
    guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
    return value
}

@inline(__always)
func sysctlUInt32(_ name: String) -> UInt32? {
    var value: UInt32 = 0
    var size = MemoryLayout<UInt32>.size
    guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
    return value
}

func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: size + 1)
    guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
    return String(cString: buffer)
}

// MARK: - Locking

/// Minimal `os_unfair_lock` wrapper.
///
/// `os_unfair_lock` is the right primitive here: it is a handful of
/// instructions in the uncontended case and it hands the thread straight to the
/// kernel when contended, instead of spinning and burning a core (which matters
/// a great deal for a tool whose whole job is to watch power usage).
public final class UnfairLock: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<os_unfair_lock>

    public init() {
        storage = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        storage.initialize(to: os_unfair_lock())
    }

    deinit {
        storage.deinitialize(count: 1)
        storage.deallocate()
    }

    @inline(__always)
    public func lock() { os_unfair_lock_lock(storage) }

    @inline(__always)
    public func unlock() { os_unfair_lock_unlock(storage) }

    @inline(__always)
    public func withLock<T>(_ body: () throws -> T) rethrows -> T {
        os_unfair_lock_lock(storage)
        defer { os_unfair_lock_unlock(storage) }
        return try body()
    }
}

// MARK: - Ring buffer

/// Fixed-capacity ring buffer. Appending never allocates after `init`, which is
/// what lets the history series grow forever without ever touching the heap.
public struct RingBuffer<Element> {
    private var storage: [Element?]
    private var cursor = 0
    public private(set) var count = 0

    public init(capacity: Int) {
        storage = Array(repeating: nil, count: max(1, capacity))
    }

    public var capacity: Int { storage.count }

    public mutating func append(_ value: Element) {
        storage[cursor] = value
        cursor += 1
        if cursor == storage.count { cursor = 0 }
        if count < storage.count { count += 1 }
    }

    /// Oldest-to-newest contents.
    public var elements: [Element] {
        guard count > 0 else { return [] }
        if count < storage.count {
            return (0..<count).compactMap { storage[$0] }
        }
        return (0..<storage.count).compactMap { storage[(cursor + $0) % storage.count] }
    }

    public var last: Element? {
        guard count > 0 else { return nil }
        let index = cursor == 0 ? storage.count - 1 : cursor - 1
        return storage[index]
    }

    public mutating func removeAll() {
        for index in storage.indices { storage[index] = nil }
        cursor = 0
        count = 0
    }
}

// MARK: - Small numeric helpers

@inline(__always)
public func clamp01(_ value: Double) -> Double {
    if value.isNaN { return 0 }
    return Swift.min(1, Swift.max(0, value))
}

@inline(__always)
func safeDivide(_ numerator: Double, _ denominator: Double) -> Double {
    denominator == 0 || denominator.isNaN ? 0 : numerator / denominator
}

/// Delta between two monotonic counters, tolerant of the (rare) wrap and of a
/// process being replaced between samples.
@inline(__always)
func counterDelta(_ current: UInt64, _ previous: UInt64) -> UInt64 {
    current >= previous ? current - previous : 0
}
