import Darwin
import Foundation
import IOKit

// MARK: - SMC

/// Minimal AppleSMC client.
///
/// `SMCKeyData_t` is an 80-byte structure with a specific padding layout. Rather
/// than fight Swift's tuple bridging, the struct is modelled as a raw 80-byte
/// buffer with explicit field offsets — this is ABI-exact and avoids per-call
/// copying:
///
/// ```
///   0  uint32  key
///   4  vers        (major, minor, build, reserved, uint16 release)  -> 4..9
///  12  pLimitData  (version, length, cpu, gpu, mem)                 -> 12..27
///  28  keyInfo     (dataSize, dataType, dataAttributes)             -> 28..39
///  40  result
///  41  status
///  42  data8
///  44  data32
///  48  bytes[32]                                                    -> 48..79
/// ```
///
/// Two details are easy to get wrong and both silently yield
/// `kSMCKeyNotFound` (0x84) for every key:
///
/// 1. The four key characters are packed into a big-endian fourCC integer and
///    then stored **host-endian** (little-endian on Apple Silicon). Writing the
///    literal characters in string order produces the byte-reversed value and
///    every lookup fails.
/// 2. The `keyInfo` fields are host-endian too, unlike SMC's value payloads
///    (`sp78`, `fpe2`, `flt`), which are big-endian.
final class SMCClient {
    private static let selectorHandleYPC: UInt32 = 2
    private static let commandReadKeyInfo: UInt8 = 9
    private static let commandReadBytes: UInt8 = 5
    private static let structSize = 80

    private static let offsetKey = 0
    private static let offsetKeyInfoDataSize = 28
    private static let offsetKeyInfoDataType = 32
    private static let offsetResult = 40
    private static let offsetData8 = 42
    private static let offsetData32 = 44
    private static let offsetBytes = 48

    private var connection: io_connect_t = 0

    /// Whether `IOServiceOpen` succeeded. Reads still probe per key.
    var isOpen: Bool { connection != 0 }

    init?() {
        guard let matching = IOServiceMatching("AppleSMC") else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS, conn != 0 else {
            return nil
        }
        connection = conn
    }

    deinit {
        if connection != 0 { IOServiceClose(connection) }
    }

    func read(_ key: String) -> (type: String, bytes: [UInt8])? {
        guard connection != 0, key.utf8.count == 4 else { return nil }

        var infoInput = [UInt8](repeating: 0, count: Self.structSize)
        var infoOutput = [UInt8](repeating: 0, count: Self.structSize)
        Self.writeKey(&infoInput, key)
        infoInput[Self.offsetData8] = Self.commandReadKeyInfo
        guard call(&infoInput, &infoOutput) else { return nil }
        guard infoOutput[Self.offsetResult] == 0 else { return nil }

        let dataSize = Self.readUInt32(infoOutput, Self.offsetKeyInfoDataSize)
        let dataType = Self.readUInt32(infoOutput, Self.offsetKeyInfoDataType)
        guard dataSize > 0, dataSize <= 32 else { return nil }

        var byteInput = [UInt8](repeating: 0, count: Self.structSize)
        var byteOutput = [UInt8](repeating: 0, count: Self.structSize)
        Self.writeKey(&byteInput, key)
        Self.writeUInt32(&byteInput, Self.offsetKeyInfoDataSize, dataSize)
        byteInput[Self.offsetData8] = Self.commandReadBytes
        guard call(&byteInput, &byteOutput) else { return nil }
        guard byteOutput[Self.offsetResult] == 0 else { return nil }

        let end = Self.offsetBytes + Int(dataSize)
        guard end <= byteOutput.count else { return nil }
        return (Self.fourCC(dataType), Array(byteOutput[Self.offsetBytes..<end]))
    }

    // MARK: - Value decoding

    func double(_ key: String) -> Double? {
        guard let (type, bytes) = read(key) else { return nil }
        return Self.decode(type: type, bytes: bytes)
    }

    func integer(_ key: String) -> Int? {
        guard let value = double(key), value.isFinite else { return nil }
        let rounded = value.rounded()
        // Keep well inside the exactly-representable integer range so a
        // corrupted SMC payload can never trap `Int(_:)`.
        guard abs(rounded) <= 9_007_199_254_740_992 else { return nil }
        return Int(rounded)
    }

    static func decode(type rawType: String, bytes: [UInt8]) -> Double? {
        let type = rawType.trimmingCharacters(in: .whitespaces)
        switch type {
        case "sp78":
            guard bytes.count >= 2 else { return nil }
            return Double(Int16(bitPattern: be16(bytes))) / 256
        case "sp87":
            guard bytes.count >= 2 else { return nil }
            return Double(Int16(bitPattern: be16(bytes))) / 128
        case "fpe2":
            guard bytes.count >= 2 else { return nil }
            return Double(be16(bytes)) / 4
        case "ui8", "flag":
            guard let first = bytes.first else { return nil }
            return Double(first)
        case "ui16":
            guard bytes.count >= 2 else { return nil }
            return Double(be16(bytes))
        case "si16":
            guard bytes.count >= 2 else { return nil }
            return Double(Int16(bitPattern: be16(bytes)))
        case "ui32":
            guard bytes.count >= 4 else { return nil }
            return Double(be32(bytes))
        case "flt":
            guard bytes.count >= 4 else { return nil }
            // SMC's byte-oriented types (`ui32`, `sp78`, `fpe2`) are big-endian,
            // but `flt ` is a literal C float kept in *host* byte order.
            // Decoding it big-endian turns a 1193 RPM fan reading into 5e+25.
            return Double(Float(bitPattern: le32(bytes)))
        default:
            return nil
        }
    }

    @inline(__always)
    private static func be16(_ bytes: [UInt8]) -> UInt16 {
        UInt16(bytes[0]) << 8 | UInt16(bytes[1])
    }

    @inline(__always)
    private static func be32(_ bytes: [UInt8]) -> UInt32 {
        UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
    }

    @inline(__always)
    private static func le32(_ bytes: [UInt8]) -> UInt32 {
        UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
    }

    // MARK: - Plumbing

    private func call(_ input: inout [UInt8], _ output: inout [UInt8]) -> Bool {
        var outputSize = Self.structSize
        let status = input.withUnsafeBytes { inputRaw -> kern_return_t in
            output.withUnsafeMutableBytes { outputRaw in
                IOConnectCallStructMethod(
                    connection,
                    Self.selectorHandleYPC,
                    inputRaw.baseAddress,
                    Self.structSize,
                    outputRaw.baseAddress,
                    &outputSize
                )
            }
        }
        return status == KERN_SUCCESS
    }

    /// FourCC value stored host-endian — see the note on this type.
    private static func writeKey(_ buffer: inout [UInt8], _ key: String) {
        let bytes = Array(key.utf8)
        guard bytes.count == 4 else { return }
        let fourCharCode = bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        writeUInt32(&buffer, offsetKey, fourCharCode)
    }

    private static func fourCC(_ value: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ]
        return String(bytes: bytes, encoding: .ascii) ?? ""
    }

    /// Host-endian write (the keyInfo fields are native, not big-endian).
    private static func writeUInt32(_ buffer: inout [UInt8], _ offset: Int, _ value: UInt32) {
        buffer[offset] = UInt8(truncatingIfNeeded: value)
        buffer[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
        buffer[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
        buffer[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }

    /// Host-endian read.
    private static func readUInt32(_ buffer: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(buffer[offset])
            | UInt32(buffer[offset + 1]) << 8
            | UInt32(buffer[offset + 2]) << 16
            | UInt32(buffer[offset + 3]) << 24
    }
}

// MARK: - HID temperature sensors

/// Reads the SoC temperature sensors through the private
/// `IOHIDEventSystemClient` API.
///
/// On Apple Silicon the SMC no longer exposes the classic `TC0P`/`Tg0D` keys, so
/// this is the only way to get die temperatures without root. Every symbol is
/// resolved with `dlsym`; if anything is missing the reader degrades to an empty
/// list instead of failing.
///
/// ## Why the sensor list is curated and cached
///
/// `IOHIDServiceClientCopyEvent` is an IPC round-trip to the HID event system
/// costing roughly 1 ms. The system publishes ~57 temperature services, so
/// reading them all costs **~52 ms per pass** — by far the most expensive thing
/// SysPeek could do. Two mitigations:
///
/// * The service list is built **once** and filtered to the handful of sensors
///   that mean something (CPU clusters, GPU, battery, NAND), de-duplicated by
///   name. That is ~16 services instead of 57.
/// * The service references are retained, so no re-enumeration per read.
///
/// `ThermalSampler` then reads this on a slow cadence, since temperature is a
/// slow-moving signal.
final class HIDTemperatureReader {
    private typealias CreateClientFn = @convention(c) (UnsafeRawPointer?) -> UnsafeMutableRawPointer?
    private typealias SetMatchingFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?) -> Void
    private typealias CopyServicesFn = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    private typealias CopyPropertyFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?) -> UnsafeMutableRawPointer?
    private typealias CopyEventFn = @convention(c) (UnsafeMutableRawPointer?, Int64, Int32, Int64) -> UnsafeMutableRawPointer?
    private typealias GetFloatValueFn = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Double

    private static let eventTypeTemperature: Int64 = 15
    private static let fieldTemperatureLevel: Int32 = 15 << 16

    /// Preferred marker substrings → semantic role, first match wins.
    ///
    /// Apple renames thermal sensors between SoC generations, so the CPU rules
    /// span several families rather than one exact string. An M1 publishes
    /// `pACC MTR Temp Sensor2` / `SOC MTR Temp Sensor1`; an M5 publishes
    /// `PMU tdie1` / `PMU2 tdie7` and no cluster sensors at all.
    private static let primaryRules: [(marker: String, role: String)] = [
        ("pACC MTR Temp Sensor", "cpu"),
        ("eACC MTR Temp Sensor", "cpu"),
        ("sACC MTR Temp Sensor", "cpu"),
        ("SOC MTR Temp Sensor", "cpu"),
        ("CPU MTR Temp Sensor", "cpu"),
        ("GPU MTR Temp Sensor", "gpu"),
        ("gas gauge battery", "battery"),
        ("NAND", "other"),
    ]

    /// Consulted only when no primary CPU family exists on the machine.
    ///
    /// On an M1 the `PMU tdie*` sensors belong to a *different domain* than the
    /// CPU cluster sensors, so folding them in would silently redefine what
    /// "CPU temperature" means (and add 15 services to poll). On an M5 they are
    /// all that exists. Hence: fallback, not peer.
    private static let fallbackRules: [(marker: String, role: String)] = [
        ("tdie", "cpu"),
    ]

    /// Upper bound on how many services to poll per role.
    ///
    /// Die sensors inside one package track each other to within about a
    /// degree, and SysPeek reports the maximum, so polling all 24 of them on an
    /// M5 changes the answer by ~1 °C while costing ~2 ms each.
    private static let maxPerRole = 6

    private static func match(_ name: String, in rules: [(marker: String, role: String)]) -> String? {
        rules.first { name.localizedCaseInsensitiveContains($0.marker) }?.role
    }

    /// Classifies a whole machine's worth of sensor names at once.
    ///
    /// Batched rather than per-name on purpose: whether `tdie` counts as a CPU
    /// sensor depends on whether the machine published any cluster sensors,
    /// which is only knowable by looking at the entire list.
    static func classify(names: [String]) -> [String?] {
        var roles = names.map { match($0, in: primaryRules) }
        if !roles.contains("cpu") {
            for index in names.indices where roles[index] == nil {
                roles[index] = match(names[index], in: fallbackRules)
            }
        }
        return roles
    }

    /// Evenly spaced subset that always includes both ends of the list.
    ///
    /// The earlier `Int(i * n / limit)` sampling never reached the last item —
    /// with 7 sensors and a limit of 6 the final sensor was never read — and
    /// depended on the arbitrary HID enumeration order. Callers sort by name
    /// first so a given machine always polls the same set.
    static func strided<T>(_ items: [T], limit: Int) -> [T] {
        guard limit > 0, items.count > limit else { return items }
        if limit == 1 { return [items[items.count / 2]] }
        return (0..<limit).map { index in
            let position = Int(
                (Double(index) * Double(items.count - 1) / Double(limit - 1)).rounded()
            )
            return items[min(items.count - 1, max(0, position))]
        }
    }

    private let setMatching: SetMatchingFn?
    private let copyServices: CopyServicesFn?
    private let copyProperty: CopyPropertyFn?
    private let copyEvent: CopyEventFn?
    private let getFloatValue: GetFloatValueFn?

    private var client: CFTypeRef?
    private var services: [CFTypeRef] = []
    private var roles: [String] = []
    private var names: [String] = []
    private var built = false
    private var lastRebuildAt: UInt64 = 0
    private let rebuildInterval: TimeInterval = 60
    private let emptyRebuildRetry: TimeInterval = 5

    var isAvailable: Bool { client != nil }

    init() {
        let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)
            ?? dlopen(nil, RTLD_LAZY)

        func load<T>(_ name: String, _ type: T.Type) -> T? {
            guard let handle, let symbol = dlsym(handle, name) else { return nil }
            return unsafeBitCast(symbol, to: T.self)
        }

        let createClient = load("IOHIDEventSystemClientCreate", CreateClientFn.self)
        setMatching = load("IOHIDEventSystemClientSetMatching", SetMatchingFn.self)
        copyServices = load("IOHIDEventSystemClientCopyServices", CopyServicesFn.self)
        copyProperty = load("IOHIDServiceClientCopyProperty", CopyPropertyFn.self)
        copyEvent = load("IOHIDServiceClientCopyEvent", CopyEventFn.self)
        getFloatValue = load("IOHIDEventGetFloatValue", GetFloatValueFn.self)

        guard let createClient, let setMatching, copyServices != nil,
              copyProperty != nil, copyEvent != nil, getFloatValue != nil,
              let rawClient = createClient(nil)
        else { return }

        client = Unmanaged<CFTypeRef>.fromOpaque(rawClient).takeRetainedValue()

        // PrimaryUsagePage 0xff00 / PrimaryUsage 5 selects the Apple vendor
        // temperature sensor collection.
        let matching: [String: Any] = ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5]
        let dictionary = matching as CFDictionary
        setMatching(
            Unmanaged.passUnretained(client!).toOpaque(),
            Unmanaged.passUnretained(dictionary).toOpaque()
        )
    }

    func read() -> [SensorSample] {
        guard client != nil, let copyEvent, let getFloatValue else { return [] }

        let now = MachClock.now()
        let age = lastRebuildAt == 0
            ? TimeInterval.infinity
            : machDeltaToSeconds(counterDelta(now, lastRebuildAt))
        let interval = services.isEmpty ? emptyRebuildRetry : rebuildInterval
        if !built || age >= interval {
            rebuildServiceList(at: now)
        }
        guard !services.isEmpty else { return [] }

        var sensors = [SensorSample]()
        sensors.reserveCapacity(services.count)

        for index in services.indices {
            let opaque = Unmanaged.passUnretained(services[index]).toOpaque()
            guard let eventPointer = copyEvent(opaque, Self.eventTypeTemperature, 0, 0) else { continue }
            // Copy rule: the event is +1. Hand it to ARC so it is released
            // after the value has been read (the earlier raw pointer leaked
            // one event per sensor per refresh).
            let event = Unmanaged<CFTypeRef>.fromOpaque(eventPointer).takeRetainedValue()
            let value = withExtendedLifetime(event) {
                getFloatValue(eventPointer, Self.fieldTemperatureLevel)
            }
            // Reject the sentinels HID returns for sensors that are present but
            // not reporting, and any physically implausible reading.
            guard value > 0, value < 150 else { continue }

            var sensor = SensorSample()
            sensor.name = names[index]
            sensor.value = value
            sensor.role = roles[index]
            sensors.append(sensor)
        }
        if sensors.isEmpty {
            // Every retained handle stopped answering (typically a stale
            // service after sleep/wake — IOHID events are not retained). Force
            // a fresh enumeration on the next refresh instead of waiting a
            // full period with no readings.
            lastRebuildAt = 0
        }
        return sensors
    }

    private func rebuildServiceList(at now: UInt64) {
        built = true
        lastRebuildAt = now

        guard let client, let copyServices, let copyProperty else { return }

        let opaqueClient = Unmanaged.passUnretained(client).toOpaque()
        guard let servicesPointer = copyServices(opaqueClient) else { return }
        let array = Unmanaged<CFArray>.fromOpaque(servicesPointer).takeRetainedValue()
        let count = CFArrayGetCount(array)
        guard count > 0 else { return }

        var seen = Set<String>()
        // Retain each candidate while `array` is still in use: storing raw
        // pointers and retaining after the loop would rely on `array` outliving
        // its last use.
        var entries = [(service: CFTypeRef, name: String)]()
        entries.reserveCapacity(count)

        for index in 0..<count {
            guard let servicePointer = CFArrayGetValueAtIndex(array, index) else { continue }
            let service = UnsafeMutableRawPointer(mutating: servicePointer)

            let productKey = "Product" as CFString
            var name = ""
            if let propertyPointer = copyProperty(service, Unmanaged.passUnretained(productKey).toOpaque()) {
                let value = Unmanaged<CFTypeRef>.fromOpaque(propertyPointer).takeRetainedValue()
                name = (value as? String) ?? ""
            }
            guard !name.isEmpty, seen.insert(name).inserted else { continue }
            let retained = Unmanaged<CFTypeRef>.fromOpaque(service).retain().takeRetainedValue()
            entries.append((service: retained, name: name))
        }
        guard !entries.isEmpty else { return }

        // Classify the whole list at once, then retain a bounded subset per role.
        let classifications = Self.classify(names: entries.map(\.name))
        var byRole: [String: [(service: CFTypeRef, name: String)]] = [:]
        for (index, entry) in entries.enumerated() {
            guard let role = classifications[index] else { continue }
            byRole[role, default: []].append(entry)
        }

        // Roles in sorted order and candidates sorted by name so a given
        // machine always polls the same set, independent of HID enumeration.
        var newServices = [CFTypeRef]()
        var newNames = [String]()
        var newRoles = [String]()
        for role in byRole.keys.sorted() {
            let candidates = (byRole[role] ?? []).sorted { $0.name < $1.name }
            for candidate in Self.strided(candidates, limit: Self.maxPerRole) {
                newServices.append(candidate.service)
                newNames.append(candidate.name)
                newRoles.append(role)
            }
        }
        guard !newServices.isEmpty else { return }
        services = newServices
        names = newNames
        roles = newRoles
    }

    /// One-shot enumeration of **every** published temperature service, with the
    /// role SysPeek would assign. Nothing is retained: this exists for the
    /// `--sensors` diagnostic, not for the sampling loop.
    func snapshotAll() -> [(name: String, value: Double, role: String?)] {
        guard let client, let copyServices, let copyProperty, let copyEvent, let getFloatValue else {
            return []
        }

        let opaqueClient = Unmanaged.passUnretained(client).toOpaque()
        guard let servicesPointer = copyServices(opaqueClient) else { return [] }
        let array = Unmanaged<CFArray>.fromOpaque(servicesPointer).takeRetainedValue()
        let count = CFArrayGetCount(array)
        guard count > 0 else { return [] }

        var collected = [(service: CFTypeRef, name: String)]()
        collected.reserveCapacity(count)
        var seen = Set<String>()

        for index in 0..<count {
            guard let servicePointer = CFArrayGetValueAtIndex(array, index) else { continue }
            let service = UnsafeMutableRawPointer(mutating: servicePointer)

            let productKey = "Product" as CFString
            var name = ""
            if let propertyPointer = copyProperty(service, Unmanaged.passUnretained(productKey).toOpaque()) {
                let value = Unmanaged<CFTypeRef>.fromOpaque(propertyPointer).takeRetainedValue()
                name = (value as? String) ?? ""
            }
            guard !name.isEmpty, seen.insert(name).inserted else { continue }
            let retained = Unmanaged<CFTypeRef>.fromOpaque(service).retain().takeRetainedValue()
            collected.append((service: retained, name: name))
        }

        let classifications = Self.classify(names: collected.map(\.name))

        var result = [(name: String, value: Double, role: String?)]()
        result.reserveCapacity(collected.count)
        for (index, entry) in collected.enumerated() {
            var reading = Double.nan
            if let eventPointer = copyEvent(
                Unmanaged.passUnretained(entry.service).toOpaque(),
                Self.eventTypeTemperature, 0, 0
            ) {
                let event = Unmanaged<CFTypeRef>.fromOpaque(eventPointer).takeRetainedValue()
                reading = withExtendedLifetime(event) {
                    getFloatValue(eventPointer, Self.fieldTemperatureLevel)
                }
            }
            result.append((name: entry.name, value: reading, role: classifications[index]))
        }

        return result.sorted { $0.name < $1.name }
    }
}

// MARK: - Diagnostics

/// Raw SMC probing, exposed for the `syspeek --smc` troubleshooting flag.
/// Handy when a machine reports no fan or no temperature: it shows exactly
/// which keys the firmware answers and what it returns.
public enum SMCDiagnostics {
    /// Keys worth probing when diagnosing an unfamiliar Mac.
    public static let defaultKeys = [
        "FNum", "F0Ac", "F0Mn", "F0Mx", "F0Tg",
        "TC0P", "TC0D", "Tp09", "Tp0P", "TB0T", "TG0D", "#KEY",
    ]

    public static func probe(keys: [String] = defaultKeys) -> [(key: String, detail: String)] {
        guard let smc = SMCClient(), smc.isOpen else {
            return [("AppleSMC", "无法打开 AppleSMC 服务（该机型可能不提供 SMC 接口）")]
        }
        return keys.map { key in
            guard let (type, bytes) = smc.read(key) else {
                return (key, "读取失败（键不存在或无权限）")
            }
            let hex = bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
            if let value = SMCClient.decode(type: type, bytes: bytes) {
                return (key, "类型 \(type.trimmingCharacters(in: .whitespaces))  值 \(value)  原始 [\(hex)]")
            }
            return (key, "类型 \(type)  原始 [\(hex)]  （未识别的类型）")
        }
    }
}

/// Raw sensor enumeration, exposed for the `syspeek --sensors` troubleshooting
/// flag. Deploying to an unfamiliar Mac is exactly when this matters: Apple
/// renames its thermal sensors between SoC generations, so a curated filter
/// that works on one chip can silently match nothing on the next.
public enum ThermalDiagnostics {
    /// Every published HID temperature service, with the role SysPeek assigns.
    /// A `nil` role means the service is present but ignored.
    public static func allSensors() -> [(name: String, value: Double, role: String?)] {
        HIDTemperatureReader().snapshotAll()
    }
}

// MARK: - Sampler

/// Thermal data with a deliberately slow refresh.
///
/// Reading every die sensor costs ~15 ms of HID IPC. Temperature moves on a
/// multi-second timescale, so the default is to re-read every 3 s and serve the
/// cached values in between — turning a 5 %-of-a-core cost into well under 1 %.
/// The thermal *pressure* state is refreshed on every call regardless, since it
/// is a cheap in-process read and is the signal that actually changes fast.
public final class ThermalSampler {
    // Created on first use so a disabled thermal module never opens AppleSMC
    // or creates an IOHIDEventSystemClient.
    private lazy var smc: SMCClient? = SMCClient()
    private lazy var hid = HIDTemperatureReader()

    /// Seconds between sensor refreshes.
    public var refreshInterval: TimeInterval = 3.0

    private var cached = ThermalSample()
    private var lastRefresh: UInt64 = 0

    /// SMC keys are probed once; only the keys that answered are polled after
    /// that, which keeps the steady-state cost to a couple of IOConnect calls.
    private var activeTemperatureKeys: [(key: String, role: String)] = []
    private var fanCount: Int?
    private var fanReprobeCountdown = 0
    private var smcProbed = false

    private static let cpuCandidates = [
        "Tp09", "Tp0T", "Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0X", "Tp0b",
        "Tp1h", "Tp1t", "Tp1p", "Tp1l",
        "TC0P", "TC0D", "TC0E", "TC0F", "TC0H", "TC0J", "TCXC",
    ]
    private static let gpuCandidates = ["Tg0D", "Tg0L", "Tg0T", "Tg0P", "TG0D", "TG0P", "TG0T"]
    private static let batteryCandidates = ["TB0T", "TB1T", "TB2T"]

    public init() {}

    public func sample() -> ThermalSample {
        let now = MachClock.now()
        let intervalNanos = UInt64(max(0, refreshInterval) * 1_000_000_000 / MachClock.timebase)

        if lastRefresh != 0, now &- lastRefresh < intervalNanos {
            var result = cached
            // Pressure is cheap and moves quickly; always report it fresh.
            result.state = Self.currentThermalState()
            return result
        }
        lastRefresh = now

        var result = ThermalSample()
        result.state = Self.currentThermalState()

        var merged = hid.read()
        let hidCount = merged.count
        let hidHasCPU = merged.contains { $0.role == "cpu" }
        let hidHasGPU = merged.contains { $0.role == "gpu" }
        let hidHasBattery = merged.contains { $0.role == "battery" }
        var smcAddedAny = false

        if let smc {
            result.fanRPMs = readFans(smc)

            // Fill only the roles HID could not provide. The old code treated
            // any non-empty HID result (even a lone NAND or battery sensor) as
            // "HID wins" and never consulted SMC, leaving CPU/GPU nil.
            let needCPU = !hidHasCPU
            let needGPU = !hidHasGPU
            let needBattery = !hidHasBattery
            if needCPU || needGPU || needBattery {
                let smcSensors = readSMCTemperatures(smc)
                for sensor in smcSensors {
                    let add = (sensor.role == "cpu" && needCPU)
                        || (sensor.role == "gpu" && needGPU)
                        || (sensor.role == "battery" && needBattery)
                    if add {
                        merged.append(sensor)
                        smcAddedAny = true
                    }
                }
            }
        }

        if !merged.isEmpty {
            let hidProvidedRole = hidHasCPU || hidHasGPU || hidHasBattery
            if hidProvidedRole || (hidCount > 0 && !smcAddedAny) {
                result.source = "hid"
            } else {
                result.source = "smc"
            }
            result.sensors = Array(merged.prefix(32))
            Self.classify(sensors: merged, into: &result)
        }

        cached = result
        return result
    }

    // MARK: - Fans

    private func readFans(_ smc: SMCClient) -> [Int] {
        if fanReprobeCountdown > 0 { fanReprobeCountdown -= 1 }

        // Re-probe after a failed or zero-fan read. Invalid values (negative,
        // > 8) reset to nil so a transient bad `FNum` does not disable fan
        // reporting for the lifetime of the process.
        if (fanCount == nil || fanCount == 0), fanReprobeCountdown <= 0 {
            if let reported = smc.integer("FNum"), reported >= 0, reported <= 8 {
                fanCount = reported
            } else {
                fanCount = nil
            }
            fanReprobeCountdown = 40
        }
        guard let count = fanCount, count > 0, count <= 8 else { return [] }

        var rpms = [Int]()
        rpms.reserveCapacity(count)
        for index in 0..<count {
            if let rpm = smc.integer("F\(index)Ac"), rpm >= 0, rpm <= 30_000 {
                rpms.append(rpm)
            }
        }
        return rpms
    }

    // MARK: - SMC temperature fallback (Intel Macs)

    private func readSMCTemperatures(_ smc: SMCClient) -> [SensorSample] {
        // Keep probing while nothing answered: a transient failure at startup
        // (SMC busy, key not ready yet) previously marked the probe as done and
        // left SMC temperatures permanently empty.
        if !smcProbed || activeTemperatureKeys.isEmpty {
            var probed = [(key: String, role: String)]()
            for key in Self.cpuCandidates where Self.isPlausible(smc.double(key)) {
                probed.append((key, "cpu"))
            }
            for key in Self.gpuCandidates where Self.isPlausible(smc.double(key)) {
                probed.append((key, "gpu"))
            }
            for key in Self.batteryCandidates where Self.isPlausible(smc.double(key)) {
                probed.append((key, "battery"))
            }
            activeTemperatureKeys = probed
            smcProbed = !probed.isEmpty
        }

        var sensors = [SensorSample]()
        sensors.reserveCapacity(activeTemperatureKeys.count)
        for entry in activeTemperatureKeys {
            guard let value = smc.double(entry.key), Self.isPlausible(value) else { continue }
            var sensor = SensorSample()
            sensor.name = entry.key
            sensor.value = value
            sensor.role = entry.role
            sensors.append(sensor)
        }
        return sensors
    }

    private static func isPlausible(_ value: Double?) -> Bool {
        guard let value else { return false }
        return value > 1 && value < 130
    }

    // MARK: - Classification

    private static func classify(sensors: [SensorSample], into result: inout ThermalSample) {
        var cpuValues = [Double]()
        var gpuValues = [Double]()
        var batteryValues = [Double]()

        for sensor in sensors {
            switch sensor.role {
            case "cpu": cpuValues.append(sensor.value)
            case "gpu": gpuValues.append(sensor.value)
            case "battery": batteryValues.append(sensor.value)
            default: continue
            }
        }

        // Reporting the hottest sensor is more useful than a mean: it is what
        // actually drives thermal throttling.
        result.cpuTemperature = cpuValues.max()
        result.gpuTemperature = gpuValues.max()
        result.batteryTemperature = batteryValues.max()
    }

    private static func currentThermalState() -> ThermalState {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .unknown
        }
    }
}
