import Darwin
import Foundation

/// Interface counters read straight out of the routing table.
///
/// `sysctl(NET_RT_IFLIST2)` is preferred over `getifaddrs` for one reason: it
/// writes into a buffer we own and reuse forever, so a 1 Hz sampler performs
/// zero heap allocations. `getifaddrs` mallsocates and frees the whole interface
/// list on every single call.
public final class NetworkSampler {
    private struct Counters {
        var received: UInt64
        var sent: UInt64
    }

    private struct InterfaceSnapshot {
        var name: String
        var counters: Counters
        var packetsReceived: UInt64
        var packetsSent: UInt64
        var inputErrors: UInt64
        var outputErrors: UInt64
        var isLoopback: Bool
        var isUp: Bool
        var isVirtual: Bool
    }

    private var buffer = [UInt8]()
    private var previous: [String: Counters] = [:]
    private var lastTimestamp: UInt64 = 0

    public init() {}

    public func sample() -> NetworkSample {
        let now = MachClock.now()
        let wall = lastTimestamp == 0 ? 0 : machDeltaToSeconds(counterDelta(now, lastTimestamp))
        lastTimestamp = now

        var result = NetworkSample()
        let interfaces = readInterfaces()
        guard !interfaces.isEmpty else { return result }

        var next = [String: Counters](minimumCapacity: interfaces.count)
        var list = [NetworkInterfaceSample]()
        list.reserveCapacity(interfaces.count)

        for interface in interfaces {
            next[interface.name] = interface.counters

            var item = NetworkInterfaceSample()
            item.name = interface.name
            item.totalReceived = interface.counters.received
            item.totalSent = interface.counters.sent
            item.packetsReceived = interface.packetsReceived
            item.packetsSent = interface.packetsSent
            item.inputErrors = interface.inputErrors
            item.outputErrors = interface.outputErrors
            item.isLoopback = interface.isLoopback
            item.isUp = interface.isUp
            item.isVirtual = interface.isVirtual

            if wall > 0, let last = previous[interface.name] {
                // macOS 27 truncates both byte counters to their low 32 bits
                // for ad-hoc-signed binaries, so either direction can wrap on
                // its own. Reconstruct a near-ceiling wrap into a seamless
                // delta; any other decrease is treated as an interface reset
                // (delta 0 with a fresh baseline) instead of a multi-GB spike.
                item.received = Double(Self.wrappingDelta(interface.counters.received, last.received)) / wall
                item.sent = Double(Self.wrappingDelta(interface.counters.sent, last.sent)) / wall
            }

            list.append(item)
        }

        previous = next

        // Loopback traffic is excluded from the headline numbers: it is real
        // work, but counting it makes "network usage" double-count local IPC.
        // Virtual/tunnel/bridge interfaces are excluded too: VPN traffic shows
        // up on both en0 and utun0, and VM traffic on both en0 and vmenet0.
        for item in list where !item.isLoopback && !item.isVirtual {
            result.received += item.received
            result.sent += item.sent
            result.totalReceived += item.totalReceived
            result.totalSent += item.totalSent
        }

        list.sort { $0.name < $1.name }
        result.interfaces = list
        return result
    }

    // MARK: - Parsing

    /// Virtual/tunnel/bridge interfaces whose bytes are already carried by a
    /// physical interface (or are not real network traffic at all).
    static func isVirtualInterface(_ name: String) -> Bool {
        let prefixes = [
            "utun", "ipsec", "awdl", "llw", "anpi", "bridge", "vmenet",
            "gif", "stf", "nan", "ap", "pktap", "feth", "vmnet", "tap", "tun",
        ]
        return prefixes.contains { name.hasPrefix($0) }
    }

    /// Delta that tolerates a 32-bit wrap.
    ///
    /// On macOS 27, ad-hoc-signed binaries read both `ifi_ibytes` and
    /// `ifi_obytes` from `NET_RT_IFLIST2` as their low 32 bits: an interface
    /// that has moved 17.8 GB reads back as 644 MB (the value modulo 2^32).
    /// `netstat` (and platform-signed processes) see the full 64-bit values,
    /// and `getifaddrs` shows the same truncated values as this sysctl.
    ///
    /// That makes *rates* exact (a delta of the low 32 bits is still the true
    /// delta, as long as less than 4 GB moved between two samples) but it means
    /// both counters wrap every few gigabytes on a busy link. A plain
    /// subtraction would go negative once per wrap, which `counterDelta` clamps
    /// to zero and shows as a one-tick stall. Reconstructing the wrap keeps the
    /// series continuous.
    ///
    /// A counter *reset* (interface recreated) also presents as a decrease,
    /// typically from an arbitrary value to zero. Only treat a decrease as a
    /// wrap when the old low word was close to the 32-bit ceiling; otherwise
    /// treat it as a reset and report zero for that tick.
    @inline(__always)
    static func wrappingDelta(_ current: UInt64, _ previous: UInt64) -> UInt64 {
        if current >= previous { return current - previous }
        let low = UInt64(UInt32(truncatingIfNeeded: previous))
        let high = UInt64(UInt32(truncatingIfNeeded: current))
        guard low >= 0xF000_0000 else { return 0 }
        return (UInt64(UInt32.max) - low) + 1 + high
    }

    private func readInterfaces() -> [InterfaceSnapshot] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]

        var length = 0
        guard sysctl(&mib, 6, nil, &length, nil, 0) == 0, length > 0 else { return [] }
        // Grow only; in steady state this never reallocates.
        if buffer.count < length {
            buffer = [UInt8](repeating: 0, count: length + 4096)
        }

        guard sysctl(&mib, 6, &buffer, &length, nil, 0) == 0 else { return [] }

        var interfaces = [InterfaceSnapshot]()
        interfaces.reserveCapacity(16)

        buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0

            while offset + MemoryLayout<if_msghdr2>.size <= length {
                let header = base.advanced(by: offset).assumingMemoryBound(to: if_msghdr2.self)
                let messageLength = Int(header.pointee.ifm_msglen)
                guard messageLength > 0 else { break }

                if Int32(header.pointee.ifm_type) == RTM_IFINFO2, Int32(header.pointee.ifm_addrs) & RTA_IFP != 0 {
                    let name = interfaceName(base: base, headerOffset: offset, limit: length)
                    if !name.isEmpty {
                        let data = header.pointee.ifm_data
                        let flags = header.pointee.ifm_flags
                        interfaces.append(
                            InterfaceSnapshot(
                                name: name,
                                counters: Counters(received: data.ifi_ibytes, sent: data.ifi_obytes),
                                packetsReceived: data.ifi_ipackets,
                                packetsSent: data.ifi_opackets,
                                inputErrors: data.ifi_ierrors,
                                outputErrors: data.ifi_oerrors,
                                isLoopback: (flags & IFF_LOOPBACK) != 0,
                                isUp: (flags & IFF_UP) != 0,
                                isVirtual: Self.isVirtualInterface(name)
                            )
                        )
                    }
                }
                offset += messageLength
            }
        }

        return interfaces
    }

    /// The interface name lives in the `sockaddr_dl` that immediately follows
    /// the `if_msghdr2` when `RTA_IFP` is set.
    private func interfaceName(base: UnsafeRawPointer, headerOffset: Int, limit: Int) -> String {
        let addressOffset = headerOffset + MemoryLayout<if_msghdr2>.size
        guard addressOffset + MemoryLayout<sockaddr_dl>.size <= limit else { return "" }

        let link = base.advanced(by: addressOffset).assumingMemoryBound(to: sockaddr_dl.self)
        guard Int32(link.pointee.sdl_family) == AF_LINK else { return "" }

        let nameLength = Int(link.pointee.sdl_nlen)
        guard nameLength > 0, nameLength <= 32 else { return "" }

        var bytes = [CChar](repeating: 0, count: 33)
        withUnsafeBytes(of: link.pointee.sdl_data) { data in
            for index in 0..<min(nameLength, data.count) {
                bytes[index] = CChar(bitPattern: data[index])
            }
        }
        return String(cString: bytes)
    }
}
