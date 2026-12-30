import Darwin
import Foundation
import os

// MARK: - Mach clock

/// Drift-free monotonic clock built on `mach_continuous_time`.
///
/// `mach_continuous_time` is the cheapest monotonic clock on Darwin that keeps
/// counting while the machine sleeps. The earlier code used
/// `mach_absolute_time`, which pauses during sleep: after a wake-up the first
/// sampling window only covered awake time, so rates divided by a too-small
/// denominator (and refresh throttles thought no time had passed).
///
/// All sampling deltas in SysPeek are expressed in these units and converted
/// once, using a cached timebase, so the hot path never divides.
public enum MachClock {
    /// nanoseconds-per-tick. Computed once; `mach_timebase_info` is not free.
    public static let timebase: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom != 0 else { return 1 }
        return Double(info.numer) / Double(info.denom)
    }()

    @inline(__always)
    public static func now() -> UInt64 { mach_continuous_time() }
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
///
/// Storage is a plain contiguous array with a moving head index, so reading the
/// whole series is a pair of `append(contentsOf:)` copies rather than an
/// `Optional` unwrap plus per-element modulo.
public struct RingBuffer<Element> {
    private var storage: [Element] = []
    private var head = 0
    private var maxCapacity: Int

    public init(capacity: Int) {
        maxCapacity = max(1, capacity)
        storage.reserveCapacity(maxCapacity)
    }

    public var capacity: Int { maxCapacity }

    public var count: Int { storage.count }

    public mutating func append(_ value: Element) {
        if storage.count < maxCapacity {
            storage.append(value)
        } else {
            storage[head] = value
            head += 1
            if head == maxCapacity { head = 0 }
        }
    }

    /// Oldest-to-newest contents.
    public var elements: [Element] {
        let count = storage.count
        if count < maxCapacity || head == 0 { return storage }
        var result = [Element]()
        result.reserveCapacity(count)
        result.append(contentsOf: storage[head...])
        result.append(contentsOf: storage[..<head])
        return result
    }

    public var last: Element? {
        guard !storage.isEmpty else { return nil }
        if storage.count < maxCapacity { return storage[storage.count - 1] }
        let index = head == 0 ? maxCapacity - 1 : head - 1
        return storage[index]
    }

    public mutating func removeAll() {
        storage.removeAll(keepingCapacity: true)
        head = 0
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

/// Delta between two monotonic counters, tolerant of a process being replaced
/// between samples.
@inline(__always)
func counterDelta(_ current: UInt64, _ previous: UInt64) -> UInt64 {
    current >= previous ? current - previous : 0
}

/// Delta between two 32-bit CPU tick counters that legitimately wrap.
///
/// `host_statistics(HOST_CPU_LOAD_INFO)` and `host_processor_info` return
/// `natural_t` ticks. On a machine that stays awake for weeks the idle counter
/// crosses 2^32 and resets; treating that as "no information" (as the generic
/// `counterDelta` does) leaves only the small busy delta in the window, which
/// normalizes to a bogus 100% CPU sample. Unsigned wrapping subtraction is the
/// exact answer.
@inline(__always)
func wrappingTickDelta(_ current: UInt32, _ previous: UInt32) -> UInt64 {
    UInt64(current &- previous)
}
