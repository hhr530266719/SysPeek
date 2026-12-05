import Foundation
import IOKit

// Thin wrappers over the IORegistry property API. Each call returns a +1
// CFType that `takeRetainedValue` hands to ARC, so there is nothing to release
// manually.

@inline(__always)
func ioProperty(_ entry: io_registry_entry_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue()
}

@inline(__always)
func ioInt(_ entry: io_registry_entry_t, _ key: String) -> Int64? {
    (ioProperty(entry, key) as? NSNumber)?.int64Value
}

@inline(__always)
func ioDouble(_ entry: io_registry_entry_t, _ key: String) -> Double? {
    (ioProperty(entry, key) as? NSNumber)?.doubleValue
}

@inline(__always)
func ioBool(_ entry: io_registry_entry_t, _ key: String) -> Bool? {
    (ioProperty(entry, key) as? NSNumber)?.boolValue
}

@inline(__always)
func ioString(_ entry: io_registry_entry_t, _ key: String) -> String? {
    ioProperty(entry, key) as? String
}

/// The IORegistry entry's own name, e.g. `AGXAcceleratorG16X`.
func ioEntryName(_ entry: io_registry_entry_t) -> String {
    var buffer = [CChar](repeating: 0, count: 128)
    if IORegistryEntryGetName(entry, &buffer) == KERN_SUCCESS {
        return String(cString: buffer)
    }
    return ""
}
