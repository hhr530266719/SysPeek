import SysPeekCore
import SwiftUI

// MARK: - Building blocks

/// Horizontal usage bar with a severity-coloured fill.
struct MetricBar: View {
    let value: Double
    var height: CGFloat = 6
    var tint: Color?

    /// Usage semantics: green when idle, red when saturated.
    static func color(for value: Double) -> Color {
        color(for: Gauge.severity(forUsage: value))
    }

    /// Charge semantics: green when full, red when nearly empty.
    static func chargeColor(for charge: Double) -> Color {
        color(for: Gauge.severity(forCharge: charge))
    }

    static func healthColor(for health: Double) -> Color {
        color(for: Gauge.severity(forHealth: health))
    }

    private static func color(for severity: GaugeSeverity) -> Color {
        switch severity {
        case .good: return .green
        case .elevated: return .yellow
        case .high: return .orange
        case .critical: return .red
        }
    }

    var body: some View {
        // A single Canvas draws both capsules without a GeometryReader and two
        // extra SwiftUI layout nodes. The popover refreshes once a second, and
        // the repeated layout passes were the largest cost when it was open.
        Canvas { context, size in
            let radius = size.height / 2
            let track = Path(
                roundedRect: CGRect(origin: .zero, size: size),
                cornerRadius: radius
            )
            context.fill(track, with: .color(Color.primary.opacity(0.12)))

            let fraction = clamp01(value)
            guard fraction > 0 else { return }
            let fillWidth = size.width * fraction
            let fill = Path(
                roundedRect: CGRect(x: 0, y: 0, width: max(fillWidth, 1), height: size.height),
                cornerRadius: min(radius, fillWidth / 2)
            )
            context.fill(fill, with: .color(tint ?? Self.color(for: value)))
        }
        .frame(height: height)
    }
}

/// Line chart drawn by a single `Canvas` — no subviews, no `GeometryReader`.
struct Sparkline: View {
    let values: [Double]
    var tint: Color = .accentColor
    /// When true the y-axis is pinned to 0...1 (CPU, memory); otherwise it
    /// auto-scales to the window's peak, which is what you want for throughput.
    var normalized = false

    var body: some View {
        Canvas { context, size in
            guard values.count > 1 else { return }
            let peak = max(values.max() ?? 0, normalized ? 1 : 0.000_001)
            var path = Path()
            for (index, value) in values.enumerated() {
                let x = size.width * CGFloat(index) / CGFloat(values.count - 1)
                let ratio = min(1, max(0, normalized ? value : value / peak))
                let y = size.height * (1 - CGFloat(ratio)) * 0.9 + 1
                if index == 0 {
                    path.move(to: CGPoint(x: x, y: y))
                } else {
                    path.addLine(to: CGPoint(x: x, y: y))
                }
            }
            context.stroke(
                path,
                with: .color(tint.opacity(0.9)),
                style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round)
            )
        }
    }
}

struct Caption: View {
    let label: String
    let value: String
    var tint: Color = .secondary

    var body: some View {
        // Concatenated Text renders as one run instead of an HStack of two
        // separate text views, which keeps the popover's layout tree small.
        // The font is applied to the result so both halves share it.
        (Text(label).foregroundStyle(.tertiary)
            + Text(" ")
            + Text(value).foregroundStyle(tint).monospacedDigit())
            .font(.system(size: 10))
    }
}

struct SectionTitle: View {
    let text: String
    var trailing: String?

    var body: some View {
        HStack {
            Text(text).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            Spacer()
            if let trailing {
                Text(trailing).font(.system(size: 10)).foregroundStyle(.tertiary).monospacedDigit()
            }
        }
    }
}

// MARK: - Popover

struct PopoverView: View {
    @ObservedObject var model: MonitorModel

    private var snapshot: Snapshot { model.snapshot }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            header
            Divider()
            cpuSection
            memorySection
            if snapshot.gpu.available { gpuSection }
            ioSection
            powerSection
            Divider()
            processSection
            Divider()
            footer
        }
        .padding(12)
        .frame(width: 380)
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("SysPeek").font(.system(size: 13, weight: .semibold))
            Text(snapshot.system.chip)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            Text("已运行 " + Format.uptime(snapshot.system.uptime))
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .monospacedDigit()
        }
    }

    // MARK: CPU

    private var cpuSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("CPU").font(.system(size: 11, weight: .medium)).frame(width: 30, alignment: .leading)
                MetricBar(value: snapshot.cpu.usage)
                Text(Format.percent(snapshot.cpu.usage, decimals: 1))
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .frame(width: 48, alignment: .trailing)
            }
            Sparkline(values: model.history.cpu, tint: .accentColor, normalized: true)
                .frame(height: 18)
            HStack(spacing: 12) {
                Caption(label: "用户", value: Format.percent(snapshot.cpu.user, decimals: 1))
                Caption(label: "系统", value: Format.percent(snapshot.cpu.system, decimals: 1))
                Caption(
                    label: "负载",
                    value: String(format: "%.2f", snapshot.cpu.loadAverage1)
                )
                Spacer()
                if snapshot.cpu.performanceCores > 0 {
                    Caption(label: "核心", value: "P\(snapshot.cpu.performanceCores) E\(snapshot.cpu.efficiencyCores)")
                }
            }
            if !snapshot.cpu.perCore.isEmpty {
                CoreGrid(values: snapshot.cpu.perCore, classes: snapshot.cpu.perCoreClass)
            }
        }
    }

    // MARK: Memory

    private var memorySection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("内存").font(.system(size: 11, weight: .medium)).frame(width: 30, alignment: .leading)
                MetricBar(value: snapshot.memory.usedFraction)
                Text(Format.percent(snapshot.memory.usedFraction, decimals: 1))
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .frame(width: 48, alignment: .trailing)
            }
            Sparkline(values: model.history.memory, tint: .teal, normalized: true)
                .frame(height: 18)
            HStack(spacing: 12) {
                Caption(label: "已用", value: Format.bytes(snapshot.memory.used) + " / " + Format.bytes(snapshot.memory.total))
                if snapshot.memory.swapTotal > 0 {
                    Caption(label: "交换", value: Format.bytes(snapshot.memory.swapUsed))
                }
                Spacer()
                Caption(
                    label: "压力",
                    value: snapshot.memory.pressure.label,
                    tint: snapshot.memory.pressure == .normal ? .secondary : .orange
                )
            }
            HStack(spacing: 12) {
                Caption(label: "App", value: Format.bytes(snapshot.memory.app))
                Caption(label: "联动", value: Format.bytes(snapshot.memory.wired))
                Caption(label: "压缩", value: Format.bytes(snapshot.memory.compressed))
                Caption(label: "缓存", value: Format.bytes(snapshot.memory.cached))
                Spacer()
            }
        }
    }

    // MARK: GPU

    private var gpuSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("GPU").font(.system(size: 11, weight: .medium)).frame(width: 30, alignment: .leading)
                MetricBar(value: snapshot.gpu.utilization)
                Text(Format.percent(snapshot.gpu.utilization, decimals: 1))
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .frame(width: 48, alignment: .trailing)
            }
            HStack(spacing: 12) {
                Caption(label: "显存", value: Format.bytes(snapshot.gpu.memoryInUse))
                Caption(label: "渲染器", value: Format.percent(snapshot.gpu.rendererUtilization))
                if snapshot.media.available, snapshot.media.gpuWatts > 0.005 {
                    Caption(label: "3D 功耗", value: Format.watts(snapshot.media.gpuWatts))
                }
                Spacer()
                // The media engine is a separate block from the 3D pipe above.
                // Showing it here is what turns "GPU idle, CPU pegged" from a
                // mystery into an answer.
                if snapshot.media.available {
                    Caption(
                        label: "媒体引擎",
                        value: !snapshot.media.decoderReporting
                            ? "不可读"
                            : (snapshot.media.isHardwareDecoding
                                ? "硬解中 " + Format.rate(snapshot.media.decoderBytesPerSecond)
                                : "空闲"),
                        tint: snapshot.media.isHardwareDecoding ? .green : .secondary
                    )
                    .help(
                        snapshot.media.decoderReporting
                            ? "IOReport 解码器流量：空闲时为 0，硬解时为数 GB/s"
                            : "此机型（M5）的 IOReport 不产出 AVD 解码器计数器；“不可读”不代表空闲，可看独立进程 VTDecoderXPCService 是否在耗 CPU"
                    )
                }
            }
        }
    }

    // MARK: Network + disk

    private var ioSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text("网络").font(.system(size: 11, weight: .medium)).frame(width: 30, alignment: .leading)
                Text("↓ " + Format.rate(snapshot.network.received))
                    .font(.system(size: 11)).foregroundStyle(.green).monospacedDigit()
                Text("↑ " + Format.rate(snapshot.network.sent))
                    .font(.system(size: 11)).foregroundStyle(.blue).monospacedDigit()
                Spacer()
                Sparkline(values: model.history.networkDown, tint: .green)
                    .frame(width: 56, height: 16)
            }
            HStack(spacing: 8) {
                Text("磁盘").font(.system(size: 11, weight: .medium)).frame(width: 30, alignment: .leading)
                Text("R " + Format.rate(snapshot.disk.readBytesPerSecond))
                    .font(.system(size: 11)).foregroundStyle(.cyan).monospacedDigit()
                Text("W " + Format.rate(snapshot.disk.writeBytesPerSecond))
                    .font(.system(size: 11)).foregroundStyle(.purple).monospacedDigit()
                Spacer()
                if let root = snapshot.disk.volumes.first(where: { $0.mountPoint == "/" }) {
                    Caption(label: "可用", value: Format.bytes(root.free))
                }
            }
        }
    }

    // MARK: Battery + thermal

    /// Battery charge as a 0...1 fraction.
    private var charge: Double {
        Double(snapshot.battery.percentage) / 100
    }

    /// Mirrors the CLI wording: `isPluggedIn` alone does not mean charging.
    /// A 45 W adapter under heavy load can leave the battery discharging even
    /// while AC is attached, which used to be labelled "充电" next to a
    /// negative wattage.
    private var batteryStateLabel: String {
        let battery = snapshot.battery
        if battery.isCharging { return "充电" }
        if battery.isFullyCharged { return "已充满" }
        if battery.isPluggedIn { return "已接通电源" }
        return "放电"
    }

    private var powerSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            if snapshot.battery.isPresent {
                HStack(spacing: 8) {
                    Text("电池").font(.system(size: 11, weight: .medium)).frame(width: 30, alignment: .leading)
                    // Fill is the charge itself: 88 % battery means an 88 %-full
                    // bar that is green, not a 12 %-full bar that is red.
                    MetricBar(value: charge, tint: MetricBar.chargeColor(for: charge))
                        .frame(width: 70)
                    Text("\(snapshot.battery.percentage)%")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .frame(width: 40, alignment: .trailing)
                    Spacer()
                    Caption(
                        label: batteryStateLabel,
                        value: String(format: "%+.1f W", snapshot.battery.watts)
                    )
                    Caption(label: "剩余", value: Format.minutes(snapshot.battery.minutesRemaining))
                }
                HStack(spacing: 12) {
                    Caption(label: "循环", value: "\(snapshot.battery.cycleCount) 次")
                    if snapshot.battery.healthFraction > 0 {
                        Caption(
                            label: "健康",
                            value: Format.percent(snapshot.battery.healthFraction, decimals: 1),
                            tint: MetricBar.healthColor(for: snapshot.battery.healthFraction)
                        )
                    }
                    if let adapter = snapshot.battery.adapterWatts {
                        Caption(label: "适配器", value: "\(adapter)W")
                    }
                    Spacer()
                }
            }
            if snapshot.thermal.source != "unavailable" {
                HStack(spacing: 12) {
                    Text("温度").font(.system(size: 11, weight: .medium)).frame(width: 30, alignment: .leading)
                    if let cpu = snapshot.thermal.cpuTemperature {
                        Caption(label: "CPU", value: Format.celsius(cpu))
                    }
                    if let gpu = snapshot.thermal.gpuTemperature {
                        Caption(label: "GPU", value: Format.celsius(gpu))
                    }
                    if !snapshot.thermal.fanRPMs.isEmpty {
                        Caption(label: "风扇", value: snapshot.thermal.fanRPMs.map(String.init).joined(separator: "/") + " RPM")
                    }
                    Spacer()
                    Caption(
                        label: "热压力",
                        value: snapshot.thermal.state.label,
                        tint: snapshot.thermal.state == .nominal ? .secondary : .orange
                    )
                }
            }
        }
    }

    // MARK: Processes

    private var processSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("进程").font(.system(size: 11, weight: .medium))
                Text("\(snapshot.processReadableCount)/\(snapshot.processCount)")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                Spacer()
                Picker("", selection: $model.sort) {
                    ForEach(ProcessSort.allCases, id: \.self) { key in
                        Text(key.label).tag(key)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .controlSize(.mini)
                .frame(width: 76)
            }

            HStack(spacing: 6) {
                Text("名称").frame(maxWidth: .infinity, alignment: .leading)
                Text("CPU").frame(width: 44, alignment: .trailing)
                Text("内存").frame(width: 58, alignment: .trailing)
                Text(secondaryLabel).frame(width: 58, alignment: .trailing)
            }
            .font(.system(size: 9))
            .foregroundStyle(.tertiary)

            ForEach(snapshot.processes) { process in
                ProcessRow(process: process, sort: model.sort)
            }

            if snapshot.processRestrictedCount > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 8))
                    Text("\(snapshot.processRestrictedCount) 个系统进程属于其他用户，需 sudo 才能读取指标")
                        .font(.system(size: 9))
                }
                .foregroundStyle(.orange.opacity(0.85))
            }
        }
    }

    private var secondaryLabel: String {
        switch model.sort {
        case .energy: return "能耗"
        case .disk: return "磁盘"
        case .wakeups: return "唤醒"
        default: return "线程"
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Caption(
                label: "采样开销",
                value: String(format: "%.2f ms (%.1f%%)",
                              model.statistics.averageSampleDuration * 1000,
                              model.statistics.overheadFraction * 100)
            )
            Spacer()
            Picker("", selection: $model.interval) {
                Text("0.5s").tag(0.5)
                Text("1s").tag(1.0)
                Text("2s").tag(2.0)
                Text("5s").tag(5.0)
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.mini)
            .frame(width: 66)

            Button {
                model.openActivityMonitor()
            } label: {
                Image(systemName: "waveform.path.ecg")
            }
            .buttonStyle(.borderless)
            .help("打开活动监视器")

            Button {
                model.quit()
            } label: {
                Image(systemName: "power")
            }
            .buttonStyle(.borderless)
            .help("退出 SysPeek")
        }
    }
}

// MARK: - Subviews

/// Per-core load, split into the performance and efficiency clusters.
///
/// The clusters are separated by a gap and drawn in different hues because on
/// Apple Silicon they mean genuinely different things: a busy E-cluster is
/// background work being absorbed cheaply, while the same load on the P-cluster
/// is what actually drains the battery and spins the fans. Load is carried by
/// bar height and fill opacity, so the hue is free to encode the core class.
struct CoreGrid: View {
    let values: [Double]
    let classes: [CoreClass]

    /// P = blue, E = teal. Deliberately not the usage heat ramp used elsewhere
    /// in the panel, so the two pieces of information do not compete.
    static func hue(for coreClass: CoreClass) -> Color {
        switch coreClass {
        case .performance: return .blue
        case .efficiency: return .teal
        case .unknown: return .gray
        }
    }

    var body: some View {
        let resolved = classes.count == values.count
            ? classes
            : Array(repeating: CoreClass.unknown, count: values.count)
        let groups = CoreTopology.group(values, by: resolved)

        HStack(alignment: .bottom, spacing: 14) {
            ForEach(groups, id: \.coreClass) { group in
                HStack(alignment: .bottom, spacing: 4) {
                    HStack(alignment: .bottom, spacing: 2) {
                        ForEach(Array(group.items.enumerated()), id: \.element.index) { ordinal, item in
                            CoreBar(
                                label: "\(group.coreClass.shortLabel)\(ordinal)",
                                usage: item.value,
                                coreClass: group.coreClass
                            )
                            .help("\(group.coreClass.label) \(ordinal)（逻辑 CPU \(item.index)）：\(Format.percent(item.value, decimals: 1))")
                        }
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        Text(group.coreClass.shortLabel)
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(Self.hue(for: group.coreClass))
                        Text(Format.percent(
                            group.items.map(\.value).reduce(0, +) / Double(max(1, group.items.count)),
                            decimals: 0
                        ))
                        .font(.system(size: 8))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    }
                }
            }
            Spacer()
        }
    }
}

struct CoreBar: View {
    let label: String
    let usage: Double
    let coreClass: CoreClass

    private let height: CGFloat = 20
    private let width: CGFloat = 8

    var body: some View {
        VStack(spacing: 1) {
            // One Canvas replaces the ZStack of three rounded rectangles.
            Canvas { context, size in
                let rect = CGRect(origin: .zero, size: size)
                let track = Path(roundedRect: rect, cornerRadius: 1)
                context.fill(track, with: .color(Color.primary.opacity(0.1)))

                let fraction = clamp01(usage)
                let fillHeight = max(1, size.height * fraction)
                let fillRect = CGRect(
                    x: 0, y: size.height - fillHeight, width: size.width, height: fillHeight
                )
                let fill = Path(
                    roundedRect: fillRect, cornerRadius: min(1, fillHeight / 2)
                )
                context.fill(
                    fill,
                    with: .color(CoreGrid.hue(for: coreClass).opacity(0.35 + 0.65 * fraction))
                )
                // A saturated core still needs to shout, whichever cluster it
                // belongs to.
                if usage >= 0.85 {
                    context.stroke(track, with: .color(Color.red.opacity(0.9)), lineWidth: 1)
                }
            }
            .frame(width: width, height: height)
            Text(label)
                .font(.system(size: 7))
                .foregroundStyle(.tertiary)
                .monospacedDigit()
        }
    }
}

struct ProcessRow: View {
    let process: ProcessSample
    let sort: ProcessSort

    var body: some View {
        HStack(spacing: 6) {
            Text(process.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(process.path.isEmpty ? process.name : process.path)
            Text(String(format: "%.1f%%", process.cpu))
                .foregroundStyle(process.cpu >= 20 ? .orange : .primary)
                .frame(width: 44, alignment: .trailing)
            Text(Format.bytes(process.memory))
                .frame(width: 58, alignment: .trailing)
            Text(secondary)
                .foregroundStyle(.secondary)
                .frame(width: 58, alignment: .trailing)
        }
        .font(.system(size: 11))
        .monospacedDigit()
    }

    private var secondary: String {
        switch sort {
        case .energy: return String(format: "%.2f W", process.energyWatts)
        case .disk: return Format.shortRate(process.diskTotal) + "/s"
        case .wakeups: return String(format: "%.0f", process.wakeups)
        default: return process.threads > 0 ? "\(process.threads)" : "—"
        }
    }
}
