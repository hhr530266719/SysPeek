import Darwin
import Foundation
import SysPeekCore

// MARK: - Interrupt handling

// A signal handler cannot capture context, so the flag is global and
// `sig_atomic_t`-typed, which is the only thing that is safe to touch here.
nonisolated(unsafe) var gInterrupted: sig_atomic_t = 0
nonisolated(unsafe) var gInterruptSignal: sig_atomic_t = 0

// MARK: - Options

struct Options {
    var interval: Double = 1.0
    var count: Int?
    var watch = false
    var top: Int = 8
    var sort: ProcessSort = .cpu
    var perCore = false
    var json = false
    var plain = false
    var compact = false
    var warmup: Double = 0.35
    var showProcesses = true
    var showNetwork = true
    var showDisk = true
    var showBattery = true
    var showThermal = true
    var showGPU = true
    var showMedia = true
    var showHelp = false
    var showVersion = false
    var smcProbe = false
    var sensorDump = false
}

let helpText = """
SysPeek — 高性能 macOS 资源监控

用法: syspeek [选项]

采样:
  -i, --interval <秒>   采样间隔, 0.05~86400 (默认 1.0)
  -n, --count <次>      采样指定次数后退出 (与 -o/-w 互斥)
  -o, --once            只输出一次 (与 -n/-w 互斥)
  -w, --watch           持续输出, 管道/重定向中同样持续 (与 -n/-o 互斥)
      --warmup <秒>     首次采样前的预热时间, 0~60 (默认 0.35)

进程:
  -t, --top <n>         进程榜显示条数, 0 表示全部 (默认 8)
  -s, --sort <键>       cpu | memory | disk | energy | wakeups | pid | name (默认 cpu)
      --no-processes    不采集进程

模块开关:
      --no-network --no-disk --no-battery --no-thermal --no-gpu --no-media

输出:
  -c, --cores           显示每核心占用
  -j, --json            输出 JSON (持续模式下为 JSON Lines)
  -C, --compact         单行紧凑输出
  -p, --plain           纯文本, 不使用 ANSI 颜色与光标重绘 (NO_COLOR 同效)
      --smc             打印 SMC 键诊断（排查风扇/温度不可用）
      --sensors         列出全部 HID 温度传感器及其归属角色
  -h, --help            显示本帮助
  -v, --version         显示版本

示例:
  syspeek                          # 终端内实时刷新
  syspeek -o                       # 采样一次并退出
  syspeek -o -j | jq .memory       # JSON 输出
  syspeek -i 0.5 -t 15 -s memory   # 每 0.5 秒, 按内存排序前 15 个进程
  syspeek -o -C                    # 状态栏风格单行
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("syspeek: " + message + "\n").utf8))
    exit(2)
}

func parseArguments(_ arguments: [String]) -> Options {
    var options = Options()
    var index = 0
    var repetitionModes = Set<String>()

    func nextValue(_ flag: String) -> String {
        index += 1
        guard index < arguments.count else { fail("\(flag) 需要一个参数") }
        return arguments[index]
    }

    func noteRepetitionMode(_ mode: String, _ flag: String) {
        if repetitionModes.contains(where: { $0 != mode }) {
            fail("\(flag) 不能与 -n/--count、-o/--once、-w/--watch 中的其他选项同时使用")
        }
        repetitionModes.insert(mode)
    }

    while index < arguments.count {
        let argument = arguments[index]
        switch argument {
        case "-i", "--interval":
            guard let value = Double(nextValue(argument)),
                  value.isFinite, value >= 0.05, value <= 86400
            else { fail("间隔必须是 0.05 到 86400 之间的有限数值") }
            options.interval = value
        case "-n", "--count":
            noteRepetitionMode("count", argument)
            guard let value = Int(nextValue(argument)), value > 0 else { fail("次数必须是正整数") }
            options.count = value
        case "-t", "--top":
            guard let value = Int(nextValue(argument)), value >= 0 else { fail("条数必须是非负整数") }
            options.top = value
        case "-s", "--sort":
            let value = nextValue(argument)
            guard let sort = ProcessSort(rawValue: value) else {
                fail("未知排序键 \(value), 可选: \(ProcessSort.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            options.sort = sort
        case "--warmup":
            guard let value = Double(nextValue(argument)),
                  value.isFinite, value >= 0, value <= 60
            else { fail("预热时间必须是 0 到 60 之间的有限数值") }
            options.warmup = value
        case "-o", "--once":
            noteRepetitionMode("once", argument)
            options.count = 1
        case "-w", "--watch":
            noteRepetitionMode("watch", argument)
            options.watch = true
        case "-c", "--cores":
            options.perCore = true
        case "-j", "--json":
            options.json = true
        case "-C", "--compact":
            options.compact = true
        case "-p", "--plain":
            options.plain = true
        case "--no-processes":
            options.showProcesses = false
        case "--no-network":
            options.showNetwork = false
        case "--no-disk":
            options.showDisk = false
        case "--no-battery":
            options.showBattery = false
        case "--no-thermal":
            options.showThermal = false
        case "--no-gpu":
            options.showGPU = false
        case "--no-media":
            options.showMedia = false
        case "-h", "--help":
            options.showHelp = true
        case "-v", "--version":
            options.showVersion = true
        case "--smc":
            options.smcProbe = true
        case "--sensors":
            options.sensorDump = true
        default:
            fail("未知参数 \(argument) (使用 --help 查看用法)")
        }
        index += 1
    }

    return options
}

// MARK: - Display width helpers

/// CJK glyphs occupy two terminal columns; `String.count` does not know that.
func displayWidth(_ text: String) -> Int {
    var width = 0
    for scalar in text.unicodeScalars {
        let value = scalar.value
        let isWide = (value >= 0x1100 && value <= 0x115F)
            || (value >= 0x2E80 && value <= 0xA4CF)
            || (value >= 0xAC00 && value <= 0xD7A3)
            || (value >= 0xF900 && value <= 0xFAFF)
            || (value >= 0xFE30 && value <= 0xFE6F)
            || (value >= 0xFF00 && value <= 0xFF60)
            || (value >= 0xFFE0 && value <= 0xFFE6)
        width += isWide ? 2 : 1
    }
    return width
}

func pad(_ text: String, to width: Int, rightAligned: Bool = false) -> String {
    let padding = max(0, width - displayWidth(text))
    let spaces = String(repeating: " ", count: padding)
    return rightAligned ? spaces + text : text + spaces
}

func truncate(_ text: String, to width: Int) -> String {
    guard displayWidth(text) > width, width > 1 else { return text }
    var result = ""
    var used = 0
    for character in text {
        let characterWidth = displayWidth(String(character))
        if used + characterWidth > width - 1 { break }
        result.append(character)
        used += characterWidth
    }
    return result + "…"
}

// MARK: - Rendering

func heatColor(
    _ palette: ANSIPalette,
    _ value: Double,
    _ text: String,
    low: Double = 0.5,
    high: Double = 0.8
) -> String {
    palette.heat(value, text, low: low, high: high)
}

func renderHeader(_ snapshot: Snapshot, _ options: Options, _ palette: ANSIPalette) -> String {
    let system = snapshot.system
    let left = palette.bold("SysPeek")
    var parts = [
        system.chip,
        system.osVersion,
        "运行 " + Format.uptime(system.uptime),
    ]
    if options.showProcesses {
        parts.append("\(snapshot.processCount) 进程")
    }
    parts.append(String(format: "采样 %.2f ms", snapshot.sampleDuration * 1000))
    return left + palette.dim("  ·  " + parts.joined(separator: "  ·  "))
}

func renderCPU(_ snapshot: Snapshot, _ options: Options, _ palette: ANSIPalette) -> [String] {
    let cpu = snapshot.cpu
    var lines = [String]()

    let bar = heatColor(palette, cpu.usage, Format.bar(cpu.usage, width: 16))
    var line = "CPU   [" + bar + "] "
    line += pad(Format.percent(cpu.usage, decimals: 1), to: 6, rightAligned: true)
    line += palette.dim("   用户 ") + pad(Format.percent(cpu.user, decimals: 1), to: 5, rightAligned: true)
    line += palette.dim("  系统 ") + pad(Format.percent(cpu.system, decimals: 1), to: 5, rightAligned: true)
    line += palette.dim("   负载 ") + String(format: "%.2f %.2f %.2f", cpu.loadAverage1, cpu.loadAverage5, cpu.loadAverage15)
    if cpu.performanceCores > 0 {
        line += palette.dim("   P:\(cpu.performanceCores) E:\(cpu.efficiencyCores)")
    } else {
        line += palette.dim("   \(cpu.coreCount) 核")
    }
    lines.append(line)

    if options.perCore, !cpu.perCore.isEmpty {
        // Grouped into the performance and efficiency clusters, in different
        // colours. Apple Silicon numbers the E block first, so P first here is
        // a deliberate reorder -- the labels make it unambiguous.
        let classes = cpu.perCoreClass.count == cpu.perCore.count
            ? cpu.perCoreClass
            : Array(repeating: CoreClass.unknown, count: cpu.perCore.count)

        let blocks = ["▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"]
        func block(_ usage: Double) -> String {
            let level = Int(clamp01(usage) * Double(blocks.count - 1))
            return blocks[min(blocks.count - 1, max(0, level))]
        }

        var line = palette.dim("      每核心 ")
        var isFirst = true
        for group in CoreTopology.group(cpu.perCore, by: classes) {
            if !isFirst { line += "   " }
            isFirst = false

            let mean = group.items.map(\.value).reduce(0, +) / Double(max(1, group.items.count))
            let tint: (String) -> String
            switch group.coreClass {
            case .performance: tint = palette.blue
            case .efficiency: tint = palette.green
            case .unknown: tint = palette.white
            }
            line += palette.bold(group.coreClass.shortLabel) + " "
            line += tint(group.items.map { block($0.value) }.joined())
            line += palette.dim(" " + Format.percent(mean, decimals: 0))
        }
        lines.append(line)
    }
    return lines
}

func renderMemory(_ snapshot: Snapshot, _ palette: ANSIPalette) -> [String] {
    let memory = snapshot.memory
    let bar = heatColor(palette, memory.usedFraction, Format.bar(memory.usedFraction, width: 16))
    var line = "内存  [" + bar + "] "
    line += pad(Format.percent(memory.usedFraction, decimals: 1), to: 6, rightAligned: true)
    line += "   " + Format.bytes(memory.used) + " / " + Format.bytes(memory.total)
    if memory.swapTotal > 0 {
        line += palette.dim("   交换 ") + Format.bytes(memory.swapUsed) + " / " + Format.bytes(memory.swapTotal)
    }
    line += palette.dim("   压力 ") + heatColor(
        palette,
        memory.pressure == .critical ? 1 : (memory.pressure == .warning ? 0.6 : 0.1),
        memory.pressure.label
    )

    var detail = "      " + palette.dim("App ") + Format.bytes(memory.app)
    detail += palette.dim("  ·  联动 ") + Format.bytes(memory.wired)
    detail += palette.dim("  ·  压缩 ") + Format.bytes(memory.compressed)
    detail += palette.dim("  ·  缓存 ") + Format.bytes(memory.cached)
    detail += palette.dim("  ·  空闲 ") + Format.bytes(memory.free)
    // `top` reports a larger "used" because it counts the file cache; showing
    // both numbers stops the two tools from looking like they disagree.
    detail += palette.dim("  ·  含缓存 ") + Format.bytes(memory.usedIncludingCached)

    return [line, detail]
}

func renderGPU(_ snapshot: Snapshot, _ palette: ANSIPalette) -> String? {
    guard snapshot.gpu.available else { return nil }
    let gpu = snapshot.gpu
    let bar = heatColor(palette, gpu.utilization, Format.bar(gpu.utilization, width: 16))
    var line = "GPU   [" + bar + "] "
    line += pad(Format.percent(gpu.utilization, decimals: 1), to: 6, rightAligned: true)
    if gpu.memoryInUse > 0 {
        line += palette.dim("   显存 ") + Format.bytes(gpu.memoryInUse)
    }

    // The 3D engine percentage and the media engine are different blocks; both
    // are shown so "GPU idle but CPU pegged" is self-explanatory. The decoder
    // traffic is displayed rather than its wattage because the latter is a few
    // milliwatts — real, but buried in counter quantisation — while the traffic
    // is 0 B/s idle versus ~15 GB/s decoding.
    let media = snapshot.media
    if media.available {
        if media.gpuWatts > 0.005 {
            line += palette.dim("   3D ") + Format.watts(media.gpuWatts)
        }
        if !media.decoderReporting {
            // The counters exist on this machine but never report, so claiming
            // "idle" would be a false negative. Say so instead.
            line += palette.dim("   媒体引擎 不可读")
        } else if media.isHardwareDecoding {
            line += palette.dim("   媒体引擎 ")
                + palette.green("硬解中 " + Format.rate(media.decoderBytesPerSecond))
        } else {
            line += palette.dim("   媒体引擎 空闲")
        }
    }
    if gpu.rendererUtilization > 0.005 || !media.available {
        line += palette.dim("   渲染器 ") + Format.percent(gpu.rendererUtilization)
    }
    return line
}

func renderNetwork(_ snapshot: Snapshot, _ palette: ANSIPalette) -> String? {
    let network = snapshot.network
    guard !network.interfaces.isEmpty else { return nil }
    var line = "网络  " + palette.green("↓ " + pad(Format.rate(network.received), to: 11, rightAligned: true))
    line += palette.blue("   ↑ " + pad(Format.rate(network.sent), to: 11, rightAligned: true))

    let active = network.interfaces
        .filter { !$0.isLoopback && ($0.received > 512 || $0.sent > 512 || $0.totalReceived > 0) }
        .sorted { ($0.received + $0.sent) > ($1.received + $1.sent) }
        .prefix(2)
    for interface in active {
        line += palette.dim("   \(interface.name) ↓\(Format.shortRate(interface.received))/s ↑\(Format.shortRate(interface.sent))/s")
    }
    return line
}

func renderDisk(_ snapshot: Snapshot, _ palette: ANSIPalette) -> String? {
    let disk = snapshot.disk
    guard !disk.volumes.isEmpty || disk.totalReadBytes > 0 else { return nil }
    var line = "磁盘  " + palette.cyan("R " + pad(Format.rate(disk.readBytesPerSecond), to: 11, rightAligned: true))
    line += palette.magenta("   W " + pad(Format.rate(disk.writeBytesPerSecond), to: 11, rightAligned: true))

    if let root = disk.volumes.first(where: { $0.mountPoint == "/" }) ?? disk.volumes.first {
        line += palette.dim("   \(root.name) ")
        line += Format.bytes(root.free) + palette.dim(" 可用 / ") + Format.bytes(root.total)
        line += palette.dim(" (\(Format.percent(root.usedFraction)))")
    }
    return line
}

func renderBattery(_ snapshot: Snapshot, _ palette: ANSIPalette) -> String? {
    let battery = snapshot.battery
    guard battery.isPresent else { return nil }

    var line = "电池  " + heatColor(palette, 1 - Double(battery.percentage) / 100, "\(battery.percentage)%")
    if battery.isPluggedIn {
        line += palette.green(battery.isCharging ? "  充电中" : (battery.isFullyCharged ? "  已充满" : "  已接通电源"))
    } else {
        line += palette.yellow("  使用电池")
    }

    if abs(battery.watts) > 0.05 {
        let power = Format.watts(abs(battery.watts))
        line += palette.dim(battery.watts > 0 ? "  +\(power)" : "  -\(power)")
    }
    if let adapterWatts = battery.adapterWatts {
        line += palette.dim("   适配器 \(adapterWatts)W")
    }
    if battery.isCharging {
        line += palette.dim("   充满还需 ") + Format.minutes(battery.minutesRemaining)
    } else if !battery.isPluggedIn {
        line += palette.dim("   剩余 ") + Format.minutes(battery.minutesRemaining)
    }
    line += palette.dim("   循环 \(battery.cycleCount) 次")
    if battery.healthFraction > 0 {
        line += palette.dim("   健康 ") + heatColor(palette, 1 - battery.healthFraction, Format.percent(battery.healthFraction, decimals: 1), low: 0.2, high: 0.35)
    }
    if let temperature = battery.temperature {
        line += palette.dim("   ") + Format.celsius(temperature)
    }
    return line
}

func renderThermal(_ snapshot: Snapshot, _ palette: ANSIPalette) -> String? {
    let thermal = snapshot.thermal
    guard thermal.cpuTemperature != nil || !thermal.fanRPMs.isEmpty || thermal.source != "unavailable" else {
        return nil
    }
    var line = "温度  "
    if let cpu = thermal.cpuTemperature {
        line += "CPU " + heatColor(palette, (cpu - 40) / 60, Format.celsius(cpu), low: 0.35, high: 0.65)
    }
    if let gpu = thermal.gpuTemperature {
        line += palette.dim("   GPU ") + heatColor(palette, (gpu - 40) / 60, Format.celsius(gpu), low: 0.35, high: 0.65)
    }
    if !thermal.fanRPMs.isEmpty {
        let fans = thermal.fanRPMs.map(String.init).joined(separator: " / ")
        line += palette.dim("   风扇 ") + fans + " RPM"
    }
    line += palette.dim("   热压力 ") + heatColor(
        palette,
        thermal.state == .critical ? 1 : (thermal.state == .serious ? 0.8 : (thermal.state == .fair ? 0.5 : 0.1)),
        thermal.state.label
    )
    return line
}

func renderProcesses(_ snapshot: Snapshot, _ options: Options, _ palette: ANSIPalette, width: Int) -> [String] {
    guard options.showProcesses, !snapshot.processes.isEmpty else { return [] }

    var lines = [String]()
    lines.append(
        palette.dim("进程  \(snapshot.processCount) 个 · 可采样 \(snapshot.processReadableCount) · 按 \(options.sort.label) 排序 · 显示前 \(snapshot.processes.count)")
    )

    let pidWidth = 7
    let cpuWidth = 7
    let memWidth = 9
    let diskWidth = 20
    let energyWidth = 8
    let wakeWidth = 8

    // Name gets whatever is left, with a sane floor. The row prefix includes
    // the two leading and two trailing spaces that surround the columns.
    let rowPrefixWidth = 2 + pidWidth + cpuWidth + memWidth + diskWidth + energyWidth + wakeWidth + 2
    let nameWidth = max(8, width - rowPrefixWidth)

    var header = "  " + pad("PID", to: pidWidth)
    header += pad("CPU%", to: cpuWidth, rightAligned: true)
    header += pad("内存", to: memWidth, rightAligned: true)
    header += pad("磁盘 读/写", to: diskWidth, rightAligned: true)
    header += pad("能耗", to: energyWidth, rightAligned: true)
    header += pad("唤醒/s", to: wakeWidth, rightAligned: true)
    header += "  名称"
    lines.append(palette.dim(header))

    for process in snapshot.processes {
        var line = "  " + pad(String(process.pid), to: pidWidth)
        line += pad(String(format: "%.1f", process.cpu), to: cpuWidth, rightAligned: true)
        line += pad(Format.bytes(process.memory), to: memWidth, rightAligned: true)
        let io = Format.shortRate(process.diskRead) + " / " + Format.shortRate(process.diskWrite)
        line += pad(io, to: diskWidth, rightAligned: true)
        line += pad(String(format: "%.2f W", process.energyWatts), to: energyWidth, rightAligned: true)
        line += pad(String(format: "%.0f", process.wakeups), to: wakeWidth, rightAligned: true)
        line += "  " + truncate(process.name, to: nameWidth)
        lines.append(line)
    }

    if snapshot.processRestrictedCount > 0 {
        lines.append(
            palette.yellow("  ⚠ \(snapshot.processRestrictedCount) 个系统进程（WindowServer、kernel_task 等）属于其他用户，")
                + palette.dim("macOS 限制无特权进程读取其指标；用 sudo 运行可完整显示")
        )
    }
    return lines
}

func renderPanel(_ snapshot: Snapshot, _ options: Options, _ palette: ANSIPalette, width: Int) -> String {
    var lines = [String]()
    lines.append(renderHeader(snapshot, options, palette))
    lines.append(palette.dim(String(repeating: "─", count: min(width, 110))))
    lines.append(contentsOf: renderCPU(snapshot, options, palette))
    lines.append(contentsOf: renderMemory(snapshot, palette))
    if options.showGPU, let line = renderGPU(snapshot, palette) { lines.append(line) }
    if options.showNetwork, let line = renderNetwork(snapshot, palette) { lines.append(line) }
    if options.showDisk, let line = renderDisk(snapshot, palette) { lines.append(line) }
    if options.showBattery, let line = renderBattery(snapshot, palette) { lines.append(line) }
    if options.showThermal, let line = renderThermal(snapshot, palette) { lines.append(line) }
    lines.append(contentsOf: renderProcesses(snapshot, options, palette, width: width))
    return lines.joined(separator: "\n")
}

func renderCompact(_ snapshot: Snapshot, _ options: Options, palette: ANSIPalette) -> String {
    var parts = [String]()
    parts.append("CPU " + Format.percent(snapshot.cpu.usage))
    parts.append("MEM " + Format.percent(snapshot.memory.usedFraction))
    if options.showGPU, snapshot.gpu.available {
        parts.append("GPU " + Format.percent(snapshot.gpu.utilization))
    }
    if options.showNetwork {
        parts.append("NET ↓\(Format.shortRate(snapshot.network.received))/s ↑\(Format.shortRate(snapshot.network.sent))/s")
    }
    if options.showDisk {
        parts.append("DISK R\(Format.shortRate(snapshot.disk.readBytesPerSecond))/s W\(Format.shortRate(snapshot.disk.writeBytesPerSecond))/s")
    }
    if options.showBattery, snapshot.battery.isPresent {
        parts.append("BAT \(snapshot.battery.percentage)%")
    }
    if options.showThermal, let temperature = snapshot.thermal.cpuTemperature {
        parts.append(String(format: "%.0f°C", temperature))
    }
    return parts.joined(separator: " | ")
}

// MARK: - JSON

let iso8601Formatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
}()

let jsonEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .custom { date, encoder in
        var container = encoder.singleValueContainer()
        try container.encode(iso8601Formatter.string(from: date))
    }
    encoder.outputFormatting = [.sortedKeys]
    return encoder
}()

func jsonLine(_ snapshot: Snapshot) -> String {
    do {
        let data = try jsonEncoder.encode(snapshot)
        guard let text = String(data: data, encoding: .utf8) else {
            fail("JSON 编码结果不是有效 UTF-8")
        }
        return text
    } catch {
        fail("JSON 编码失败: \(error)")
    }
}

// MARK: - Terminal

func terminalWidth() -> Int {
    var size = winsize()
    if ioctl(STDOUT_FILENO, UInt(TIOCGWINSZ), &size) == 0, size.ws_col > 0 {
        return Int(size.ws_col)
    }
    if let columns = ProcessInfo.processInfo.environment["COLUMNS"], let value = Int(columns), value > 0 {
        return value
    }
    return 110
}

nonisolated(unsafe) var gStdoutClosed = false
nonisolated(unsafe) var gAltScreenActive = false

/// Unbuffered stdout writer: keeps `-w`/`-j` pipes flushing line by line and
/// turns a closed downstream pipe (EPIPE) into a clean shutdown instead of a
/// SIGPIPE crash.
func writeStdout(_ text: String) {
    guard !gStdoutClosed else { return }
    var data = Data(text.utf8)
    data.withUnsafeMutableBytes { buffer in
        guard let base = buffer.baseAddress else { return }
        let total = buffer.count
        var offset = 0
        while offset < total {
            let written = Darwin.write(STDOUT_FILENO, base.advanced(by: offset), total - offset)
            if written > 0 {
                offset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                gStdoutClosed = true
                return
            }
        }
    }
}

func beginInPlaceRedraw() {
    guard !gAltScreenActive else { return }
    gAltScreenActive = true
    // Alternate screen + absolute cursor home. Redrawing from the top-left
    // handles line wrapping and terminal resizes without relative-offset drift.
    writeStdout("\u{1B}[?1049h\u{1B}[H\u{1B}[2J\u{1B}[?25l")
}

func endInPlaceRedraw() {
    guard gAltScreenActive else { return }
    gAltScreenActive = false
    writeStdout("\u{1B}[0m\u{1B}[?25h\u{1B}[?1049l")
}

// MARK: - Entry point

let options = parseArguments(Array(CommandLine.arguments.dropFirst()))

signal(SIGPIPE, SIG_IGN)
signal(SIGINT) { _ in
    if gInterrupted == 0 { gInterruptSignal = SIGINT }
    gInterrupted = 1
}
signal(SIGTERM) { _ in
    if gInterrupted == 0 { gInterruptSignal = SIGTERM }
    gInterrupted = 1
}

atexit {
    endInPlaceRedraw()
}

if options.showHelp {
    writeStdout(helpText + "\n")
    exit(0)
}
if options.showVersion {
    writeStdout("SysPeek \(SysPeekVersion.string)\n")
    exit(0)
}
if options.smcProbe {
    writeStdout("SMC 键诊断 (\(SystemProbe.modelIdentifier) / \(SystemProbe.chipName))\n")
    for entry in SMCDiagnostics.probe() {
        writeStdout("  " + pad(entry.key, to: 8) + entry.detail + "\n")
    }
    exit(0)
}
if options.sensorDump {
    let sensors = ThermalDiagnostics.allSensors()
    writeStdout("HID 温度传感器 (\(SystemProbe.modelIdentifier) / \(SystemProbe.chipName)) — 共 \(sensors.count) 个\n")
    for sensor in sensors {
        let role = sensor.role ?? "—"
        let value = sensor.value.isFinite ? String(format: "%7.2f", sensor.value) : "   n/a"
        writeStdout("  " + pad(role, to: 9) + pad(sensor.name, to: 30) + value + "\n")
    }
    exit(0)
}

let environment = ProcessInfo.processInfo.environment
let noColor = environment["NO_COLOR"].map { !$0.isEmpty } ?? false
let isTTY = isatty(STDOUT_FILENO) == 1
let palette = ANSIPalette(
    enabled: isTTY && !options.plain && !options.json && !options.compact
        && !noColor && environment["TERM"] != "dumb"
)
let repetitions = options.count ?? (options.watch ? 0 : (isTTY ? 0 : 1))

var scope = SamplingScope()
scope.processes = options.showProcesses
scope.processDetails = options.showProcesses
scope.perCore = options.perCore
scope.network = options.showNetwork
scope.disk = options.showDisk
scope.battery = options.showBattery
scope.thermal = options.showThermal
scope.gpu = options.showGPU
scope.media = options.showMedia
scope.topProcessCount = options.top
scope.processSort = options.sort

var configuration = MonitorEngine.Configuration()
configuration.interval = options.interval
configuration.leeway = min(0.25, options.interval / 4)
configuration.scope = scope

let engine = MonitorEngine(configuration: configuration)

if options.warmup > 0 {
    engine.prime()
    // Sleep in slices so Ctrl-C/SIGTERM still interrupts the warmup.
    var remaining = options.warmup
    while remaining > 0 && gInterrupted == 0 {
        let slice = min(0.1, remaining)
        Thread.sleep(forTimeInterval: slice)
        remaining -= slice
    }
}

var width = terminalWidth()
let useInPlaceRedraw = isTTY && repetitions != 1 && !options.json && !options.compact && !options.plain

if useInPlaceRedraw && gInterrupted == 0 {
    beginInPlaceRedraw()
}

var iteration = 0
var lastPanel: String?

while true {
    if gInterrupted != 0 || gStdoutClosed { break }

    let cycleStart = Date()
    let snapshot = engine.sampleNow()

    if options.json {
        writeStdout(jsonLine(snapshot) + "\n")
    } else if options.compact {
        writeStdout(renderCompact(snapshot, options, palette: palette) + "\n")
    } else {
        width = terminalWidth()
        let panel = renderPanel(snapshot, options, palette, width: width)
        if useInPlaceRedraw {
            lastPanel = panel
            writeStdout("\u{1B}[H\u{1B}[0J" + panel + "\n")
        } else {
            writeStdout(panel + "\n\n")
        }
    }
    if gStdoutClosed { break }

    iteration += 1
    if repetitions > 0, iteration >= repetitions { break }

    // Sleep in slices so Ctrl-C stays responsive. The deadline is anchored to
    // the start of the cycle so sampling/rendering time does not stretch the
    // cadence; if a cycle overruns, the next one starts immediately instead of
    // bursting to catch up.
    let deadline = cycleStart.addingTimeInterval(options.interval)
    while true {
        if gInterrupted != 0 || gStdoutClosed { break }
        let remaining = deadline.timeIntervalSinceNow
        if remaining <= 0 { break }
        Thread.sleep(forTimeInterval: min(0.1, remaining))
    }
}

endInPlaceRedraw()
if gInterrupted == 0, useInPlaceRedraw, let lastPanel {
    writeStdout(lastPanel + "\n")
}
if gInterrupted != 0 {
    exit(128 + gInterruptSignal)
}
exit(0)
