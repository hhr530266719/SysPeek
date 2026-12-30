import Foundation

// MARK: - Byte and rate formatting

public enum Format {
    private static let byteUnits = ["B", "KB", "MB", "GB", "TB", "PB"]

    public static func bytes(_ value: UInt64) -> String {
        bytes(Double(value))
    }

    public static func bytes(_ value: Double) -> String {
        guard value.isFinite, value >= 1 else { return "0 B" }
        var (scaled, index) = scale(value, units: byteUnits)
        var decimals = (scaled >= 100 || index == 0) ? 0 : 1
        var rounded = roundValue(scaled, decimals: decimals)
        // Choose the unit *after* rounding: 1048575 B is 1023.999 KB, which
        // rounds to 1024 KB and must promote to 1.0 MB instead of printing
        // "1024 KB". Likewise 99.96 KB must print "100 KB", not "100.0 KB".
        if rounded >= 1024, index < byteUnits.count - 1 {
            scaled /= 1024
            index += 1
            decimals = (scaled >= 100 || index == 0) ? 0 : 1
            rounded = roundValue(scaled, decimals: decimals)
        } else if decimals == 1, rounded >= 100 {
            decimals = 0
            rounded = roundValue(scaled, decimals: 0)
        }
        return String(format: "%.\(decimals)f %@", rounded, byteUnits[index])
    }

    public static func rate(_ bytesPerSecond: Double) -> String {
        if !bytesPerSecond.isFinite || bytesPerSecond < 0.5 { return "0 B/s" }
        return bytes(bytesPerSecond) + "/s"
    }

    /// Compact rate used in the menu bar, where horizontal space is scarce.
    /// At most four characters (e.g. 0, 512B, 2.2M, 77K, 999K, 9.9K).
    public static func shortRate(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond >= 1 else { return "0" }
        let units = ["B", "K", "M", "G", "T", "P"]
        var scaled = bytesPerSecond
        var index = 0
        // A sub-kilobyte rate that would round to four digits ("1000B") is
        // promoted to K so the field never grows past four characters.
        if scaled >= 999.5 {
            scaled /= 1024
            index = 1
        }
        while scaled >= 1024, index < units.count - 1 {
            scaled /= 1024
            index += 1
        }
        var decimals = scaled < 9.95 ? 1 : 0
        var rounded = roundValue(scaled, decimals: decimals)
        if rounded >= 1000, index < units.count - 1 {
            // 1000K..1023K would print five characters; promote to the next
            // unit (999.6K -> 1.0M) so the field stays within four.
            scaled /= 1024
            index += 1
            decimals = scaled < 9.95 ? 1 : 0
            rounded = roundValue(scaled, decimals: decimals)
        } else if decimals == 1, rounded >= 100 {
            decimals = 0
            rounded = roundValue(scaled, decimals: 0)
        }
        return String(format: "%.\(decimals)f%@", rounded, units[index])
    }

    public static func percent(_ fraction: Double, decimals: Int = 0) -> String {
        guard fraction.isFinite else { return "—" }
        return String(format: "%.\(decimals)f%%", fraction * 100)
    }

    public static func watts(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        return String(format: "%.1f W", value)
    }

    public static func celsius(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.1f°C", value)
    }

    private static func scale(_ value: Double, units: [String]) -> (Double, Int) {
        var scaled = value
        var index = 0
        while scaled >= 1024, index < units.count - 1 {
            scaled /= 1024
            index += 1
        }
        return (scaled, index)
    }

    private static func roundValue(_ value: Double, decimals: Int) -> Double {
        let factor = pow(10.0, Double(decimals))
        return (value * factor).rounded() / factor
    }

    // MARK: - Durations

    public static func uptime(_ interval: TimeInterval) -> String {
        guard interval.isFinite, interval >= 0 else { return "—" }
        let total = Int(min(interval, 1e12))
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60

        if days > 0 { return "\(days)天 \(hours)小时" }
        if hours > 0 { return "\(hours)小时 \(minutes)分" }
        return "\(minutes)分"
    }

    public static func minutes(_ value: Int?) -> String {
        guard let value, value > 0 else { return "—" }
        let hours = value / 60
        let remainder = value % 60
        if hours > 0 { return "\(hours) 小时 \(remainder) 分" }
        return "\(remainder) 分钟"
    }

    public static func processCount(_ value: Int) -> String {
        "\(value)"
    }

    // MARK: - Bars

    /// Unicode block bar, e.g. `bar(0.4, width: 10)` -> `████░░░░░░`.
    public static func bar(_ fraction: Double, width: Int = 10) -> String {
        guard width > 0 else { return "" }
        let clamped = clamp01(fraction)
        let filled = min(width, max(0, Int((clamped * Double(width)).rounded())))
        return String(repeating: "█", count: filled)
            + String(repeating: "░", count: width - filled)
    }
}

// MARK: - Gauge severity

/// How "alarming" a 0...1 gauge reading is.
public enum GaugeSeverity: String, Codable, Sendable {
    case good, elevated, high, critical
}

/// Thresholds for the two opposite gauges SysPeek draws.
///
/// They live here, as pure functions, rather than as a boolean flag inside the
/// view layer. An earlier version reused one function with an `inverted` flag,
/// which meant the complement of the battery level was fed to *both* the fill
/// width and the colour lookup — so an 88 % battery rendered as a 12 %-filled
/// red bar. Two opposite meanings deserve two names.
public enum Gauge {
    /// Usage semantics — CPU, memory, GPU, per-core load. Saturated is bad.
    public static func severity(forUsage usage: Double) -> GaugeSeverity {
        let value = clamp01(usage)
        if value >= 0.85 { return .critical }
        if value >= 0.65 { return .high }
        if value >= 0.40 { return .elevated }
        return .good
    }

    /// Charge semantics — battery. Full is good, so the mapping is reversed.
    public static func severity(forCharge charge: Double) -> GaugeSeverity {
        let value = clamp01(charge)
        if value <= 0.10 { return .critical }
        if value <= 0.25 { return .high }
        if value <= 0.45 { return .elevated }
        return .good
    }

    /// Battery health is a charge-style gauge with its own bands: a pack below
    /// 80 % of design capacity is what Apple calls "service recommended".
    public static func severity(forHealth health: Double) -> GaugeSeverity {
        let value = clamp01(health)
        if value <= 0.60 { return .critical }
        if value <= 0.80 { return .high }
        if value <= 0.90 { return .elevated }
        return .good
    }

    /// Memory colour follows the kernel's pressure signal rather than a raw
    /// used-fraction threshold: macOS counts wired and compressed pages as
    /// "used", so a healthy 8 GB machine routinely sits above 60 % and used to
    /// render orange even while the pressure level was `normal`.
    public static func severity(forMemory pressure: MemoryPressure) -> GaugeSeverity {
        switch pressure {
        case .normal: return .good
        case .warning: return .high
        case .critical: return .critical
        case .unknown: return .good
        }
    }
}

// MARK: - ANSI

/// Terminal colours. Disabled automatically when stdout is not a TTY or when
/// `NO_COLOR` is set.
public struct ANSIPalette: Sendable {
    public var enabled: Bool

    public init(enabled: Bool) {
        self.enabled = enabled
    }

    public static var automatic: ANSIPalette {
        let isTTY = isatty(STDOUT_FILENO) == 1
        let noColor = ProcessInfo.processInfo.environment["NO_COLOR"] != nil
        return ANSIPalette(enabled: isTTY && !noColor)
    }

    private func wrap(_ code: String, _ text: String) -> String {
        enabled ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text
    }

    public func dim(_ text: String) -> String { wrap("2", text) }
    public func bold(_ text: String) -> String { wrap("1", text) }
    public func red(_ text: String) -> String { wrap("31", text) }
    public func green(_ text: String) -> String { wrap("32", text) }
    public func yellow(_ text: String) -> String { wrap("33", text) }
    public func blue(_ text: String) -> String { wrap("34", text) }
    public func magenta(_ text: String) -> String { wrap("35", text) }
    public func cyan(_ text: String) -> String { wrap("36", text) }
    public func white(_ text: String) -> String { wrap("37", text) }

    /// Green below `low`, yellow up to `high`, red above.
    public func heat(_ fraction: Double, _ text: String, low: Double = 0.5, high: Double = 0.8) -> String {
        if fraction >= high { return red(text) }
        if fraction >= low { return yellow(text) }
        return green(text)
    }
}
