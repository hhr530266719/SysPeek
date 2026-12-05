import Foundation
import IOKit

/// Battery state straight from the `AppleSmartBattery` IORegistry node.
///
/// One `IOServiceGetMatchingService` at init, then a handful of cached-handle
/// property reads per tick. On a desktop Mac the service does not exist and
/// every accessor simply reports the battery as absent.
public final class BatterySampler {
    private var service: io_service_t = 0
    private var lastRescan: UInt64 = 0
    private let rescanInterval: UInt64 = 60_000_000_000  // 60 s in Mach ns

    public init() {}

    deinit {
        if service != 0 { IOObjectRelease(service) }
    }

    public func sample() -> BatterySample {
        var result = BatterySample()
        guard let entry = batteryService() else { return result }

        let installed = ioBool(entry, "BatteryInstalled") ?? ioBool(entry, "Present") ?? false
        guard installed else { return result }
        result.isPresent = true

        let current = ioInt(entry, "CurrentCapacity") ?? 0
        let maximum = ioInt(entry, "MaxCapacity") ?? 0
        if maximum > 0 {
            result.percentage = Int((Double(current) / Double(maximum) * 100).rounded())
        } else if let rawMaximum = ioInt(entry, "AppleRawMaxCapacity"), rawMaximum > 0,
                  let rawCurrent = ioInt(entry, "AppleRawCurrentCapacity") {
            result.percentage = Int((Double(rawCurrent) / Double(rawMaximum) * 100).rounded())
        }
        result.percentage = min(100, max(0, result.percentage))

        result.isPluggedIn = ioBool(entry, "ExternalConnected") ?? false
        result.isCharging = ioBool(entry, "IsCharging") ?? false
        result.isFullyCharged = ioBool(entry, "FullyCharged") ?? false
        result.cycleCount = Int(ioInt(entry, "CycleCount") ?? 0)

        result.designCapacity = Int(ioInt(entry, "DesignCapacity") ?? 0)
        result.maxCapacity = Int(
            ioInt(entry, "AppleRawMaxCapacity") ?? ioInt(entry, "NominalChargeCapacity") ?? 0
        )
        result.currentCapacity = Int(ioInt(entry, "AppleRawCurrentCapacity") ?? current)

        if result.designCapacity > 0, result.maxCapacity > 0 {
            result.healthFraction = min(
                1.5, Double(result.maxCapacity) / Double(result.designCapacity)
            )
        }

        // Current capacity is reported in mA and voltage in mV.
        result.voltage = Double(ioInt(entry, "Voltage") ?? 0) / 1000
        let amperage = ioInt(entry, "InstantAmperage") ?? ioInt(entry, "Amperage") ?? 0
        result.amperage = Double(amperage) / 1000
        result.watts = result.voltage * result.amperage

        // `VirtualTemperature` tracks the gas-gauge sensor and agrees with the
        // SMC `TB0T` key and the HID "gas gauge battery" sensor; the plain
        // `Temperature` key reports a different, colder sense point.
        let temperatureKey = ioInt(entry, "VirtualTemperature") != nil ? "VirtualTemperature" : "Temperature"
        if let temperature = ioInt(entry, temperatureKey), temperature > 0 {
            // Centi-Celsius.
            result.temperature = Double(temperature) / 100
        }

        let remaining = result.isCharging
            ? (ioInt(entry, "AvgTimeToFull") ?? ioInt(entry, "TimeRemaining"))
            : ioInt(entry, "TimeRemaining")
        // 65535 is the "still calculating" sentinel.
        if let remaining, remaining > 0, remaining < 60 * 24 * 30 {
            result.minutesRemaining = Int(remaining)
        }

        if let details = ioProperty(entry, "AppleRawAdapterDetails") as? [[String: Any]],
           let first = details.first {
            result.adapterWatts = (first["Watts"] as? NSNumber)?.intValue
        }

        let failure = ioInt(entry, "PermanentFailureStatus") ?? 0
        if failure != 0 {
            result.condition = "需要维修"
        } else if result.healthFraction > 0, result.healthFraction < 0.8 {
            result.condition = "服务建议"
        } else {
            result.condition = "正常"
        }

        return result
    }

    private func batteryService() -> io_registry_entry_t? {
        if service != 0 {
            let now = MachClock.now()
            if now &- lastRescan < rescanInterval {
                return service
            }
            // Verify the cached handle is still alive.
            if ioProperty(service, "CurrentCapacity") != nil {
                lastRescan = now
                return service
            }
            IOObjectRelease(service)
            service = 0
        }

        guard let matching = IOServiceMatching("AppleSmartBattery") else { return nil }
        let found = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard found != 0 else { return nil }
        service = found
        lastRescan = MachClock.now()
        return service
    }
}
