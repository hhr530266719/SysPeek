import AppKit
import SysPeekCore

/// Hosts the hand-drawn AppKit popover. Nothing here links against SwiftUI:
/// after the first popover open the SwiftUI runtime kept ~25 MB of process-wide
/// caches alive until exit, which was the largest part of SysPeek's memory
/// footprint.
@MainActor
final class PopoverViewController: NSViewController {
    let content: PopoverView

    init(model: MonitorModel) {
        content = PopoverView(model: model)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        content.frame = NSRect(origin: .zero, size: content.preferredSize)
        content.autoresizingMask = [.width, .height]
        view = content
    }
}

/// A single custom-drawn AppKit view for the SysPeek popover.
///
/// Everything except the three small controls (sort menu, interval menu,
/// Activity Monitor and Quit buttons) is drawn directly with AppKit/CoreGraphics
/// in `draw(_:)`. A tick replaces the model state and marks the view dirty;
/// there is no view-hierarchy diffing and no framework cache to warm up.
@MainActor
final class PopoverView: NSView, NSViewToolTipOwner {
    // MARK: Metrics

    private enum Metrics {
        static let width: CGFloat = 380
        static let padding: CGFloat = 12
        static let sectionSpacing: CGFloat = 9
        static let itemSpacing: CGFloat = 4
        static let processSpacing: CGFloat = 5
        static let rowHeight: CGFloat = 16
        static let captionHeight: CGFloat = 13
        static let sparklineHeight: CGFloat = 18
        static let labelWidth: CGFloat = 30
        static let percentWidth: CGFloat = 48
        static let processRowHeight: CGFloat = 15
        static let footerHeight: CGFloat = 18
        static let headerHeight: CGFloat = 16
        static let cpuSectionHeight: CGFloat = 16 + 4 + 18 + 4 + 13
        static let memorySectionHeight: CGFloat = 16 + 4 + 18 + 4 + 13 + 4 + 13
        static let gpuSectionHeight: CGFloat = 16 + 4 + 13
        static let ioSectionHeight: CGFloat = 16 + 5 + 16
    }

    private enum Fonts {
        static let title = NSFont.systemFont(ofSize: 13, weight: .semibold)
        static let chip = NSFont.systemFont(ofSize: 11)
        static let uptime = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        static let section = NSFont.systemFont(ofSize: 11, weight: .medium)
        static let percent = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        static let captionLabel = NSFont.systemFont(ofSize: 10)
        static let captionValue = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        static let text = NSFont.systemFont(ofSize: 11)
        static let mono = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        static let header = NSFont.systemFont(ofSize: 9)
        static let warning = NSFont.systemFont(ofSize: 9)
        static let coreLabel = NSFont.monospacedDigitSystemFont(ofSize: 7, weight: .regular)
        static let coreSummaryBold = NSFont.systemFont(ofSize: 8, weight: .bold)
        static let coreSummary = NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .regular)
    }

    private enum Palette {
        static func color(for severity: GaugeSeverity) -> NSColor {
            switch severity {
            case .good: return .systemGreen
            case .elevated: return .systemYellow
            case .high: return .systemOrange
            case .critical: return .systemRed
            }
        }

        static func usage(_ value: Double) -> NSColor {
            color(for: Gauge.severity(forUsage: value))
        }

        static func charge(_ value: Double) -> NSColor {
            color(for: Gauge.severity(forCharge: value))
        }

        static func health(_ value: Double) -> NSColor {
            color(for: Gauge.severity(forHealth: value))
        }

        static func core(_ coreClass: CoreClass) -> NSColor {
            switch coreClass {
            case .performance: return .systemBlue
            case .efficiency: return .systemTeal
            case .unknown: return .systemGray
            }
        }
    }

    private struct HoverTip {
        let rect: NSRect
        let tip: String
    }

    private struct Geometry {
        let headerY: CGFloat
        let divider1Y: CGFloat
        let cpuY: CGFloat
        let memoryY: CGFloat
        let gpuY: CGFloat?
        let ioY: CGFloat
        let powerY: CGFloat?
        let volumeY: CGFloat
        let divider2Y: CGFloat
        let processY: CGFloat
        let processColumnsY: CGFloat
        let processRowsY: CGFloat
        let warningY: CGFloat?
        let divider3Y: CGFloat
        let footerY: CGFloat
        let height: CGFloat
        let sortRect: NSRect
        let intervalRect: NSRect
        let activityRect: NSRect
        let quitRect: NSRect
    }

    static let preferredWidth: CGFloat = Metrics.width

    // MARK: State

    private let model: MonitorModel
    private let sortPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let intervalPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let activityButton = NSButton(frame: .zero)
    private let quitButton = NSButton(frame: .zero)
    private let muteButton = NSButton(frame: .zero)
    private let volumeSlider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let volumeController = VolumeController()
    private var volumeState = VolumeController.State()

    private static let intervalValues: [Double] = [0.5, 1.0, 2.0, 5.0]

    private var lastHeight: CGFloat = 0
    private var hoverTips: [HoverTip] = []
    private var tipByTag: [NSView.ToolTipTag: String] = [:]
    private var installedTipTags: [NSView.ToolTipTag] = []
    private var installedTipRects: [NSRect] = []
    private var tooltipSyncScheduled = false

    /// Called on the main actor when the content height changes (for example
    /// when GPU/battery sections appear after the first full sample).
    var onPreferredHeightChange: ((CGFloat) -> Void)?

    // MARK: Init

    init(model: MonitorModel) {
        self.model = model
        super.init(frame: .zero)

        // Layer-backed redraws stay in one backing store. Without `wantsLayer`
        // macOS 27 promotes a live-updating borderless window onto a separate
        // GPU composition path that adds ~50 MB of IOSurface/graphics buffers.
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        applyLayerAppearance()

        configurePopup(sortPopup, titles: ProcessSort.allCases.map(\.label), action: #selector(sortChanged(_:)))
        configurePopup(intervalPopup, titles: ["0.5s", "1s", "2s", "5s"], action: #selector(intervalChanged(_:)))
        configureSymbolButton(
            activityButton,
            symbol: "waveform.path.ecg",
            fallbackTitle: "ECG",
            tooltip: "打开活动监视器",
            action: #selector(openActivityMonitor(_:))
        )
        configureSymbolButton(
            quitButton,
            symbol: "power",
            fallbackTitle: "⏻",
            tooltip: "退出 SysPeek",
            action: #selector(quitApp(_:))
        )

        volumeSlider.controlSize = .small
        volumeSlider.isContinuous = true
        volumeSlider.focusRingType = .none
        volumeSlider.isEnabled = false
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeSliderChanged(_:))
        addSubview(volumeSlider)
        configureSymbolButton(
            muteButton,
            symbol: "speaker.slash.fill",
            fallbackTitle: "🔇",
            tooltip: "静音",
            action: #selector(toggleMute(_:))
        )
        volumeController.onChange = { [weak self] state in
            self?.volumeState = state
            self?.updateVolumeControls()
        }
        updateVolumeControls()
        volumeController.start()

        model.onRenderChange = { [weak self] _ in
            self?.refreshFromModel()
        }
        refreshFromModel(notifyHeight: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        volumeController.stop()
    }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerAppearance()
    }

    private func applyLayerAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.7).cgColor
        }
    }

    var preferredSize: NSSize {
        let geometry = makeGeometry(snapshot: model.render.snapshot)
        return NSSize(width: Metrics.width, height: geometry.height)
    }

    // MARK: Controls

    private func configurePopup(_ popup: NSPopUpButton, titles: [String], action: Selector) {
        popup.controlSize = .mini
        popup.font = NSFont.systemFont(ofSize: 11)
        popup.focusRingType = .none
        popup.addItems(withTitles: titles)
        popup.target = self
        popup.action = action
        addSubview(popup)
    }

    private func configureSymbolButton(
        _ button: NSButton,
        symbol: String,
        fallbackTitle: String,
        tooltip: String,
        action: Selector
    ) {
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip) {
            button.image = image
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
        } else {
            button.title = fallbackTitle
            button.imagePosition = .noImage
        }
        button.isBordered = false
        button.contentTintColor = .secondaryLabelColor
        button.focusRingType = .none
        button.toolTip = tooltip
        button.target = self
        button.action = action
        addSubview(button)
    }

    @objc private func sortChanged(_ sender: NSPopUpButton) {
        guard let title = sender.titleOfSelectedItem,
              let sort = ProcessSort.allCases.first(where: { $0.label == title })
        else { return }
        model.sort = sort
    }

    @objc private func intervalChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard index >= 0, index < Self.intervalValues.count else { return }
        model.interval = Self.intervalValues[index]
    }

    @objc private func openActivityMonitor(_ sender: Any?) {
        model.openActivityMonitor()
    }

    @objc private func quitApp(_ sender: Any?) {
        model.quit()
    }

    // MARK: Model updates

    private func refreshFromModel(notifyHeight: Bool = true) {
        let geometry = makeGeometry(snapshot: model.render.snapshot)
        applyControlFrames(geometry)
        syncControlSelections()
        needsDisplay = true
        if abs(geometry.height - lastHeight) > 0.5 {
            lastHeight = geometry.height
            if notifyHeight {
                onPreferredHeightChange?(geometry.height)
            }
        }
    }

    private func applyControlFrames(_ geometry: Geometry) {
        sortPopup.frame = geometry.sortRect
        intervalPopup.frame = geometry.intervalRect
        activityButton.frame = geometry.activityRect
        quitButton.frame = geometry.quitRect
        muteButton.frame = NSRect(x: 46, y: geometry.volumeY, width: 18, height: 18)
        volumeSlider.frame = NSRect(x: 70, y: geometry.volumeY + 1, width: 246, height: 18)
    }

    private func updateVolumeControls() {
        let available = volumeState.available
        volumeSlider.isEnabled = available
        if available {
            volumeSlider.doubleValue = volumeState.value
        } else {
            volumeSlider.doubleValue = 0
        }

        let symbol: String
        if !available {
            symbol = "speaker"
        } else if volumeState.muted {
            symbol = "speaker.slash.fill"
        } else if volumeState.value <= 0.001 {
            symbol = "speaker.fill"
        } else if volumeState.value < 0.5 {
            symbol = "speaker.wave.1.fill"
        } else {
            symbol = "speaker.wave.2.fill"
        }
        muteButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "静音")
        muteButton.isEnabled = available
        muteButton.toolTip = available
            ? (volumeState.muted ? "取消静音" : "静音")
            : "当前音频输出不支持音量控制"
        let device = volumeState.deviceName
        volumeSlider.toolTip = available
            ? (device.isEmpty ? "音量" : "\(device) 音量")
            : "当前音频输出不支持音量控制"
        needsDisplay = true
    }

    private func syncControlSelections() {
        if sortPopup.titleOfSelectedItem != model.sort.label {
            sortPopup.selectItem(withTitle: model.sort.label)
        }
        let intervalIndex = Self.intervalValues.firstIndex { abs($0 - model.interval) < 0.0001 } ?? 1
        if intervalPopup.indexOfSelectedItem != intervalIndex {
            intervalPopup.selectItem(at: intervalIndex)
        }
    }

    // MARK: Geometry

    private func makeGeometry(snapshot: Snapshot) -> Geometry {
        let pad = Metrics.padding
        var y = pad

        let headerY = y
        y += Metrics.headerHeight + Metrics.sectionSpacing

        let divider1Y = y
        y += 1 + Metrics.sectionSpacing

        let cpuY = y
        let cpuHeight = Metrics.cpuSectionHeight + (snapshot.cpu.perCore.isEmpty ? 0 : 4 + 30)
        y += cpuHeight + Metrics.sectionSpacing

        let memoryY = y
        y += Metrics.memorySectionHeight + Metrics.sectionSpacing

        let gpuY: CGFloat?
        if snapshot.gpu.available {
            gpuY = y
            y += Metrics.gpuSectionHeight + Metrics.sectionSpacing
        } else {
            gpuY = nil
        }

        let ioY = y
        y += Metrics.ioSectionHeight + Metrics.sectionSpacing

        let hasBattery = snapshot.battery.isPresent
        let hasThermal = snapshot.thermal.source != "unavailable"
        let powerY: CGFloat?
        if hasBattery || hasThermal {
            powerY = y
            y += Self.powerSectionHeight(hasBattery: hasBattery, hasThermal: hasThermal) + Metrics.sectionSpacing
        } else {
            powerY = nil
        }

        let volumeY = y
        y += 18 + Metrics.sectionSpacing

        let divider2Y = y
        y += 1 + Metrics.sectionSpacing

        let processY = y
        let processHeaderY = y
        let sortRect = NSRect(
            x: Metrics.width - pad - 76,
            y: processHeaderY + 1,
            width: 76,
            height: 18
        )
        y += 18 + Metrics.processSpacing

        let processColumnsY = y
        y += 12 + Metrics.processSpacing

        let processRowsY = y
        let rowCount = snapshot.processes.count
        if rowCount > 0 {
            y += CGFloat(rowCount) * Metrics.processRowHeight
                + CGFloat(rowCount - 1) * Metrics.processSpacing
        }

        var warningY: CGFloat?
        if snapshot.processRestrictedCount > 0 {
            if rowCount > 0 { y += Metrics.processSpacing }
            warningY = y
            y += 12
        }

        y += Metrics.sectionSpacing
        let divider3Y = y
        y += 1 + Metrics.sectionSpacing

        let footerY = y
        y += Metrics.footerHeight + pad

        let quitRect = NSRect(
            x: Metrics.width - pad - 18,
            y: footerY,
            width: 18,
            height: 18
        )
        let activityRect = NSRect(
            x: quitRect.minX - 8 - 18,
            y: footerY,
            width: 18,
            height: 18
        )
        let intervalRect = NSRect(
            x: activityRect.minX - 8 - 66,
            y: footerY + 1,
            width: 66,
            height: 18
        )

        return Geometry(
            headerY: headerY,
            divider1Y: divider1Y,
            cpuY: cpuY,
            memoryY: memoryY,
            gpuY: gpuY,
            ioY: ioY,
            powerY: powerY,
            volumeY: volumeY,
            divider2Y: divider2Y,
            processY: processY,
            processColumnsY: processColumnsY,
            processRowsY: processRowsY,
            warningY: warningY,
            divider3Y: divider3Y,
            footerY: footerY,
            height: y,
            sortRect: sortRect,
            intervalRect: intervalRect,
            activityRect: activityRect,
            quitRect: quitRect
        )
    }

    private static func powerSectionHeight(hasBattery: Bool, hasThermal: Bool) -> CGFloat {
        var parts = 0
        var height: CGFloat = 0
        if hasBattery {
            height += 16 + 13
            parts += 2
        }
        if hasThermal {
            height += 14
            parts += 1
        }
        if parts > 1 {
            height += CGFloat(parts - 1) * 5
        }
        return height
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }

        let snapshot = model.render.snapshot
        let history = model.render.history
        let geometry = makeGeometry(snapshot: snapshot)
        hoverTips.removeAll(keepingCapacity: true)

        drawHeader(snapshot: snapshot, y: geometry.headerY)
        drawDivider(y: geometry.divider1Y)
        drawCPU(snapshot: snapshot, history: history, y: geometry.cpuY)
        drawMemory(snapshot: snapshot, history: history, y: geometry.memoryY)
        if let gpuY = geometry.gpuY {
            drawGPU(snapshot: snapshot, y: gpuY)
        }
        drawIO(snapshot: snapshot, history: history, y: geometry.ioY)
        if let powerY = geometry.powerY {
            drawPower(snapshot: snapshot, y: powerY)
        }
        drawVolume(y: geometry.volumeY)
        drawDivider(y: geometry.divider2Y)
        drawProcesses(snapshot: snapshot, y: geometry.processY, geometry: geometry)
        drawDivider(y: geometry.divider3Y)
        drawFooter(y: geometry.footerY)

        scheduleToolTipSync()
    }

    private func drawHeader(snapshot: Snapshot, y: CGFloat) {
        let title = "SysPeek"
        drawText(title, x: Metrics.padding, y: y, width: 80, font: Fonts.title, color: .labelColor)
        let titleWidth = measure(title, font: Fonts.title)

        let uptime = "已运行 " + Format.uptime(snapshot.system.uptime)
        let uptimeWidth = measure(uptime, font: Fonts.uptime)
        let uptimeX = Metrics.width - Metrics.padding - uptimeWidth
        drawText(
            uptime,
            x: uptimeX,
            y: y + 3,
            width: uptimeWidth + 1,
            font: Fonts.uptime,
            color: .tertiaryLabelColor
        )

        let chipX = Metrics.padding + titleWidth + 8
        let chipWidth = max(0, uptimeX - 8 - chipX)
        let chip = truncatedTail(snapshot.system.chip, font: Fonts.chip, maxWidth: chipWidth)
        drawText(chip, x: chipX, y: y + 2, width: chipWidth, font: Fonts.chip, color: .secondaryLabelColor)
    }

    private func drawDivider(y: CGFloat) {
        NSColor.separatorColor.setFill()
        NSBezierPath(
            rect: NSRect(x: Metrics.padding, y: y, width: Metrics.width - Metrics.padding * 2, height: 1)
        ).fill()
    }

    private func drawCPU(snapshot: Snapshot, history: MonitorEngine.History, y startY: CGFloat) {
        var y = startY
        let cpu = snapshot.cpu
        drawMetricRow(title: "CPU", value: cpu.usage, tint: nil, y: y)
        y += 16 + 4
        drawSparkline(
            values: history.cpu,
            in: NSRect(x: Metrics.padding, y: y, width: Metrics.width - Metrics.padding * 2, height: 18),
            tint: .controlAccentColor,
            normalized: true
        )
        y += 18 + 4

        var x = Metrics.padding
        x += drawCaption(
            label: "用户",
            value: Format.percent(cpu.user, decimals: 1),
            x: x,
            y: y
        ) + 12
        x += drawCaption(
            label: "系统",
            value: Format.percent(cpu.system, decimals: 1),
            x: x,
            y: y
        ) + 12
        x += drawCaption(
            label: "负载",
            value: String(format: "%.2f", cpu.loadAverage1),
            x: x,
            y: y
        )
        if cpu.performanceCores > 0 {
            let value = "P\(cpu.performanceCores) E\(cpu.efficiencyCores)"
            let width = captionWidth(label: "核心", value: value)
            drawCaption(
                label: "核心",
                value: value,
                x: Metrics.width - Metrics.padding - width,
                y: y
            )
        }
        y += Metrics.captionHeight

        if !cpu.perCore.isEmpty {
            y += 4
            drawCoreGrid(values: cpu.perCore, classes: cpu.perCoreClass, y: y)
        }
    }

    private func drawMemory(snapshot: Snapshot, history: MonitorEngine.History, y startY: CGFloat) {
        var y = startY
        let memory = snapshot.memory
        drawMetricRow(title: "内存", value: memory.usedFraction, tint: nil, y: y)
        y += 16 + 4
        drawSparkline(
            values: history.memory,
            in: NSRect(x: Metrics.padding, y: y, width: Metrics.width - Metrics.padding * 2, height: 18),
            tint: .systemTeal,
            normalized: true
        )
        y += 18 + 4

        var x = Metrics.padding
        x += drawCaption(
            label: "已用",
            value: Format.bytes(memory.used) + " / " + Format.bytes(memory.total),
            x: x,
            y: y
        ) + 12
        if memory.swapTotal > 0 {
            x += drawCaption(
                label: "交换",
                value: Format.bytes(memory.swapUsed),
                x: x,
                y: y
            ) + 12
        }
        let pressureValue = memory.pressure.label
        let pressureTint: NSColor = memory.pressure == .normal ? .secondaryLabelColor : .systemOrange
        let pressureWidth = captionWidth(label: "压力", value: pressureValue)
        drawCaption(
            label: "压力",
            value: pressureValue,
            tint: pressureTint,
            x: Metrics.width - Metrics.padding - pressureWidth,
            y: y
        )
        y += Metrics.captionHeight + 4

        x = Metrics.padding
        x += drawCaption(label: "App", value: Format.bytes(memory.app), x: x, y: y) + 12
        x += drawCaption(label: "联动", value: Format.bytes(memory.wired), x: x, y: y) + 12
        x += drawCaption(label: "压缩", value: Format.bytes(memory.compressed), x: x, y: y) + 12
        _ = drawCaption(label: "缓存", value: Format.bytes(memory.cached), x: x, y: y)
    }

    private func drawGPU(snapshot: Snapshot, y startY: CGFloat) {
        var y = startY
        let gpu = snapshot.gpu
        let media = snapshot.media
        drawMetricRow(title: "GPU", value: gpu.utilization, tint: nil, y: y)
        y += 16 + 4

        var x = Metrics.padding
        x += drawCaption(label: "显存", value: Format.bytes(gpu.memoryInUse), x: x, y: y) + 12
        x += drawCaption(
            label: "渲染器",
            value: Format.percent(gpu.rendererUtilization),
            x: x,
            y: y
        ) + 12
        if media.available, media.gpuWatts > 0.005 {
            x += drawCaption(label: "3D 功耗", value: Format.watts(media.gpuWatts), x: x, y: y) + 12
        }

        if media.available {
            let value: String
            if !media.decoderReporting {
                value = "不可读"
            } else if media.isHardwareDecoding {
                value = "硬解中 " + Format.rate(media.decoderBytesPerSecond)
            } else {
                value = "空闲"
            }
            let tip = media.decoderReporting
                ? "IOReport 解码器流量：空闲时为 0，硬解时为数 GB/s"
                : "此机型（M5）的 IOReport 不产出 AVD 解码器计数器；“不可读”不代表空闲，可看独立进程 VTDecoderXPCService 是否在耗 CPU"
            let width = captionWidth(label: "媒体引擎", value: value)
            _ = drawCaption(
                label: "媒体引擎",
                value: value,
                tint: media.isHardwareDecoding ? .systemGreen : .secondaryLabelColor,
                x: Metrics.width - Metrics.padding - width,
                y: y,
                tooltip: tip
            )
        }
    }

    private func drawIO(snapshot: Snapshot, history: MonitorEngine.History, y startY: CGFloat) {
        var y = startY
        let network = snapshot.network
        drawText(
            "网络",
            x: Metrics.padding,
            y: y + 1,
            width: Metrics.labelWidth,
            font: Fonts.section,
            color: .labelColor
        )
        var x = Metrics.padding + Metrics.labelWidth + 8
        x += drawInlineValue(
            "↓ " + Format.rate(network.received),
            x: x,
            y: y + 1,
            font: Fonts.mono,
            color: .systemGreen
        ) + 8
        _ = drawInlineValue(
            "↑ " + Format.rate(network.sent),
            x: x,
            y: y + 1,
            font: Fonts.mono,
            color: .systemBlue
        )
        drawSparkline(
            values: history.networkDown,
            in: NSRect(
                x: Metrics.width - Metrics.padding - 56,
                y: y,
                width: 56,
                height: 16
            ),
            tint: .systemGreen,
            normalized: false
        )
        y += 16 + 5

        let disk = snapshot.disk
        drawText(
            "磁盘",
            x: Metrics.padding,
            y: y + 1,
            width: Metrics.labelWidth,
            font: Fonts.section,
            color: .labelColor
        )
        x = Metrics.padding + Metrics.labelWidth + 8
        x += drawInlineValue(
            "R " + Format.rate(disk.readBytesPerSecond),
            x: x,
            y: y + 1,
            font: Fonts.mono,
            color: .systemCyan
        ) + 8
        _ = drawInlineValue(
            "W " + Format.rate(disk.writeBytesPerSecond),
            x: x,
            y: y + 1,
            font: Fonts.mono,
            color: .systemPurple
        )
        if let root = disk.volumes.first(where: { $0.mountPoint == "/" }) {
            let value = Format.bytes(root.free)
            let width = captionWidth(label: "可用", value: value)
            drawCaption(
                label: "可用",
                value: value,
                x: Metrics.width - Metrics.padding - width,
                y: y + 2
            )
        }
    }

    private func batteryStateLabel(_ battery: BatterySample) -> String {
        if battery.isCharging { return "充电" }
        if battery.isFullyCharged { return "已充满" }
        if battery.isPluggedIn { return "已接通电源" }
        return "放电"
    }

    private func drawPower(snapshot: Snapshot, y startY: CGFloat) {
        var y = startY
        let battery = snapshot.battery
        let thermal = snapshot.thermal
        let hasThermal = thermal.source != "unavailable"

        if battery.isPresent {
            drawText(
                "电池",
                x: Metrics.padding,
                y: y + 1,
                width: Metrics.labelWidth,
                font: Fonts.section,
                color: .labelColor
            )
            let charge = Double(battery.percentage) / 100
            let barX = Metrics.padding + Metrics.labelWidth + 8
            drawBar(
                value: charge,
                in: NSRect(x: barX, y: y + 5, width: 70, height: 6),
                tint: Palette.charge(charge)
            )
            drawText(
                "\(battery.percentage)%",
                x: barX + 70 + 8,
                y: y + 1,
                width: 40,
                font: Fonts.percent,
                color: .labelColor,
                alignment: .right
            )

            let remaining = Format.minutes(battery.minutesRemaining)
            let remainingWidth = captionWidth(label: "剩余", value: remaining)
            let stateValue = String(format: "%+.1f W", battery.watts)
            let stateLabel = batteryStateLabel(battery)
            let stateWidth = captionWidth(label: stateLabel, value: stateValue)
            let remainingX = Metrics.width - Metrics.padding - remainingWidth
            drawCaption(label: "剩余", value: remaining, x: remainingX, y: y + 2)
            drawCaption(
                label: stateLabel,
                value: stateValue,
                x: remainingX - 8 - stateWidth,
                y: y + 2
            )
            y += 16 + 5

            var x = Metrics.padding
            x += drawCaption(
                label: "循环",
                value: "\(battery.cycleCount) 次",
                x: x,
                y: y
            ) + 12
            if battery.healthFraction > 0 {
                x += drawCaption(
                    label: "健康",
                    value: Format.percent(battery.healthFraction, decimals: 1),
                    tint: Palette.health(battery.healthFraction),
                    x: x,
                    y: y
                ) + 12
            }
            if let adapter = battery.adapterWatts {
                _ = drawCaption(
                    label: "适配器",
                    value: "\(adapter)W",
                    x: x,
                    y: y
                )
            }
            y += Metrics.captionHeight
            if hasThermal { y += 5 }
        }

        if hasThermal {
            drawText(
                "温度",
                x: Metrics.padding,
                y: y + 1,
                width: Metrics.labelWidth,
                font: Fonts.section,
                color: .labelColor
            )
            var x = Metrics.padding + Metrics.labelWidth + 12
            if let cpu = thermal.cpuTemperature {
                x += drawCaption(label: "CPU", value: Format.celsius(cpu), x: x, y: y) + 12
            }
            if let gpu = thermal.gpuTemperature {
                x += drawCaption(label: "GPU", value: Format.celsius(gpu), x: x, y: y) + 12
            }
            if !thermal.fanRPMs.isEmpty {
                let fans = thermal.fanRPMs.map(String.init).joined(separator: "/") + " RPM"
                x += drawCaption(label: "风扇", value: fans, x: x, y: y) + 12
            }
            let stateValue = thermal.state.label
            let stateWidth = captionWidth(label: "热压力", value: stateValue)
            drawCaption(
                label: "热压力",
                value: stateValue,
                tint: thermal.state == .nominal ? .secondaryLabelColor : .systemOrange,
                x: Metrics.width - Metrics.padding - stateWidth,
                y: y
            )
        }
    }

    private func drawVolume(y: CGFloat) {
        drawText(
            "音量",
            x: Metrics.padding,
            y: y + 1,
            width: Metrics.labelWidth,
            font: Fonts.section,
            color: .labelColor
        )
        let text: String
        let color: NSColor
        if volumeState.available {
            text = Format.percent(volumeState.value, decimals: 0)
            color = volumeState.muted ? .secondaryLabelColor : .labelColor
        } else {
            text = "—"
            color = .tertiaryLabelColor
        }
        drawText(
            text,
            x: Metrics.width - Metrics.padding - 44,
            y: y + 1,
            width: 44,
            font: Fonts.percent,
            color: color,
            alignment: .right
        )
    }

    @objc private func volumeSliderChanged(_ sender: NSSlider) {
        let value = sender.doubleValue
        volumeState.value = value
        volumeState.available = true
        volumeController.setVolume(value)
        needsDisplay = true
    }

    @objc private func toggleMute(_ sender: Any?) {
        guard volumeState.available else { return }
        let muted = !volumeState.muted
        volumeState.muted = muted
        volumeController.setMuted(muted)
        updateVolumeControls()
    }

    private func drawProcesses(snapshot: Snapshot, y startY: CGFloat, geometry: Geometry) {
        var y = startY
        drawText(
            "进程",
            x: Metrics.padding,
            y: y + 1,
            width: 30,
            font: Fonts.section,
            color: .labelColor
        )
        let titleWidth = measure("进程", font: Fonts.section)
        drawText(
            "\(snapshot.processReadableCount)/\(snapshot.processCount)",
            x: Metrics.padding + titleWidth + 6,
            y: y + 2,
            width: 90,
            font: Fonts.uptime,
            color: .tertiaryLabelColor
        )

        let contentWidth = Metrics.width - Metrics.padding * 2
        let cpuWidth: CGFloat = 44
        let memoryWidth: CGFloat = 58
        let secondaryWidth: CGFloat = 58
        let gap: CGFloat = 6
        let nameWidth = contentWidth - cpuWidth - memoryWidth - secondaryWidth - gap * 3

        y = geometry.processColumnsY
        var x = Metrics.padding
        drawText(
            "名称",
            x: x,
            y: y,
            width: nameWidth,
            font: Fonts.header,
            color: .tertiaryLabelColor
        )
        x += nameWidth + gap
        drawText(
            "CPU",
            x: x,
            y: y,
            width: cpuWidth,
            font: Fonts.header,
            color: .tertiaryLabelColor,
            alignment: .right
        )
        x += cpuWidth + gap
        drawText(
            "内存",
            x: x,
            y: y,
            width: memoryWidth,
            font: Fonts.header,
            color: .tertiaryLabelColor,
            alignment: .right
        )
        x += memoryWidth + gap
        drawText(
            secondaryLabel,
            x: x,
            y: y,
            width: secondaryWidth,
            font: Fonts.header,
            color: .tertiaryLabelColor,
            alignment: .right
        )

        y = geometry.processRowsY
        for process in snapshot.processes {
            let displayName = middleTruncated(process.name, font: Fonts.text, maxWidth: nameWidth)
            drawText(
                displayName,
                x: Metrics.padding,
                y: y + 1,
                width: nameWidth,
                font: Fonts.text,
                color: .labelColor
            )
            hoverTips.append(
                HoverTip(
                    rect: NSRect(x: Metrics.padding, y: y, width: nameWidth, height: Metrics.processRowHeight),
                    tip: process.path.isEmpty ? process.name : process.path
                )
            )

            x = Metrics.padding + nameWidth + gap
            drawText(
                String(format: "%.1f%%", process.cpu),
                x: x,
                y: y + 1,
                width: cpuWidth,
                font: Fonts.mono,
                color: process.cpu >= 20 ? .systemOrange : .labelColor,
                alignment: .right
            )
            x += cpuWidth + gap
            drawText(
                Format.bytes(process.memory),
                x: x,
                y: y + 1,
                width: memoryWidth,
                font: Fonts.mono,
                color: .labelColor,
                alignment: .right
            )
            x += memoryWidth + gap
            drawText(
                secondaryValue(for: process),
                x: x,
                y: y + 1,
                width: secondaryWidth,
                font: Fonts.mono,
                color: .secondaryLabelColor,
                alignment: .right
            )
            y += Metrics.processRowHeight + Metrics.processSpacing
        }

        if let warningY = geometry.warningY {
            let warning = "⚠ \(snapshot.processRestrictedCount) 个系统进程属于其他用户，需 sudo 才能读取指标"
            drawText(
                warning,
                x: Metrics.padding,
                y: warningY + 1,
                width: contentWidth,
                font: Fonts.warning,
                color: .systemOrange.withAlphaComponent(0.85)
            )
        }
    }

    private func drawFooter(y: CGFloat) {
        let statistics = model.statistics
        let overhead = String(
            format: "%.2f ms (%.1f%%)",
            statistics.averageSampleDuration * 1000,
            statistics.overheadFraction * 100
        )
        _ = drawCaption(
            label: "采样开销",
            value: overhead,
            x: Metrics.padding,
            y: y + 2
        )
    }

    // MARK: Primitives

    private func measure(_ text: String, font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    private func drawText(
        _ text: String,
        x: CGFloat,
        y: CGFloat,
        width: CGFloat,
        font: NSFont,
        color: NSColor,
        alignment: NSTextAlignment = .left
    ) {
        guard !text.isEmpty else { return }
        let string = text as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        var drawX = x
        switch alignment {
        case .right:
            drawX = x + width - string.size(withAttributes: attributes).width
        case .center:
            drawX = x + (width - string.size(withAttributes: attributes).width) / 2
        default:
            break
        }
        string.draw(at: NSPoint(x: drawX, y: y), withAttributes: attributes)
    }

    @discardableResult
    private func drawInlineValue(
        _ text: String,
        x: CGFloat,
        y: CGFloat,
        font: NSFont,
        color: NSColor
    ) -> CGFloat {
        let width = measure(text, font: font)
        drawText(text, x: x, y: y, width: width + 1, font: font, color: color)
        return width
    }

    private func captionWidth(label: String, value: String) -> CGFloat {
        measure(label, font: Fonts.captionLabel) + 3 + measure(value, font: Fonts.captionValue)
    }

    @discardableResult
    private func drawCaption(
        label: String,
        value: String,
        tint: NSColor = .secondaryLabelColor,
        x: CGFloat,
        y: CGFloat,
        tooltip: String? = nil
    ) -> CGFloat {
        let labelWidth = measure(label, font: Fonts.captionLabel)
        let valueWidth = measure(value, font: Fonts.captionValue)
        drawText(
            label,
            x: x,
            y: y,
            width: labelWidth + 1,
            font: Fonts.captionLabel,
            color: .tertiaryLabelColor
        )
        drawText(
            value,
            x: x + labelWidth + 3,
            y: y,
            width: valueWidth + 1,
            font: Fonts.captionValue,
            color: tint
        )
        let width = labelWidth + 3 + valueWidth
        if let tooltip {
            hoverTips.append(HoverTip(rect: NSRect(x: x, y: y, width: width, height: Metrics.captionHeight), tip: tooltip))
        }
        return width
    }

    private func drawMetricRow(title: String, value: Double, tint: NSColor?, y: CGFloat) {
        drawText(
            title,
            x: Metrics.padding,
            y: y + 1,
            width: Metrics.labelWidth,
            font: Fonts.section,
            color: .labelColor
        )
        let barX = Metrics.padding + Metrics.labelWidth + 8
        let percentX = Metrics.width - Metrics.padding - Metrics.percentWidth
        let barWidth = percentX - 8 - barX
        drawBar(
            value: value,
            in: NSRect(x: barX, y: y + 5, width: barWidth, height: 6),
            tint: tint
        )
        drawText(
            Format.percent(value, decimals: 1),
            x: percentX,
            y: y + 1,
            width: Metrics.percentWidth,
            font: Fonts.percent,
            color: .labelColor,
            alignment: .right
        )
    }

    private func fillRounded(_ rect: NSRect, radius: CGFloat, color: NSColor) {
        guard rect.width > 0, rect.height > 0 else { return }
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }

    private func drawBar(value: Double, in rect: NSRect, tint: NSColor?) {
        let radius = rect.height / 2
        fillRounded(rect, radius: radius, color: .labelColor.withAlphaComponent(0.12))
        let fraction = clamp01(value)
        guard fraction > 0 else { return }
        let width = max(1, rect.width * fraction)
        let fillRect = NSRect(x: rect.minX, y: rect.minY, width: width, height: rect.height)
        fillRounded(
            fillRect,
            radius: min(radius, width / 2),
            color: tint ?? Palette.usage(value)
        )
    }

    private func drawSparkline(values: [Double], in rect: NSRect, tint: NSColor, normalized: Bool) {
        guard values.count > 1 else { return }
        let peak = max(values.max() ?? 0, normalized ? 1 : 0.000_001)
        let path = NSBezierPath()
        path.lineWidth = 1.3
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        for (index, value) in values.enumerated() {
            let x = rect.minX + rect.width * CGFloat(index) / CGFloat(values.count - 1)
            let ratio = min(1, max(0, normalized ? value : value / peak))
            let y = rect.minY + rect.height * (1 - CGFloat(ratio)) * 0.9 + 1
            if index == 0 {
                path.move(to: NSPoint(x: x, y: y))
            } else {
                path.line(to: NSPoint(x: x, y: y))
            }
        }
        tint.withAlphaComponent(0.9).setStroke()
        path.stroke()
    }

    private func drawCoreGrid(values: [Double], classes: [CoreClass], y: CGFloat) {
        let resolved = classes.count == values.count
            ? classes
            : [CoreClass](repeating: .unknown, count: values.count)
        let groups = CoreTopology.group(values, by: resolved)
        let barWidth: CGFloat = 8
        let barHeight: CGFloat = 20
        let barSpacing: CGFloat = 2
        let groupSpacing: CGFloat = 14
        var x = Metrics.padding

        for group in groups {
            var gx = x
            for (ordinal, item) in group.items.enumerated() {
                let label = "\(group.coreClass.shortLabel)\(ordinal)"
                let labelWidth = measure(label, font: Fonts.coreLabel)
                let itemWidth = max(barWidth, labelWidth)
                let barX = gx + (itemWidth - barWidth) / 2
                drawCoreBar(
                    usage: item.value,
                    coreClass: group.coreClass,
                    rect: NSRect(x: barX, y: y, width: barWidth, height: barHeight)
                )
                drawText(
                    label,
                    x: gx,
                    y: y + barHeight + 1,
                    width: itemWidth,
                    font: Fonts.coreLabel,
                    color: .tertiaryLabelColor,
                    alignment: .center
                )
                let tip = "\(group.coreClass.label) \(ordinal)（逻辑 CPU \(item.index)）：\(Format.percent(item.value, decimals: 1))"
                hoverTips.append(
                    HoverTip(
                        rect: NSRect(x: gx, y: y, width: itemWidth, height: 30),
                        tip: tip
                    )
                )
                gx += itemWidth + barSpacing
            }

            let average = group.items.map(\.value).reduce(0, +) / Double(max(1, group.items.count))
            let short = group.coreClass.shortLabel
            let percent = Format.percent(average, decimals: 0)
            let summaryX = gx + 2
            let summaryWidth = max(
                measure(short, font: Fonts.coreSummaryBold),
                measure(percent, font: Fonts.coreSummary)
            )
            drawText(
                short,
                x: summaryX,
                y: y + 8,
                width: summaryWidth,
                font: Fonts.coreSummaryBold,
                color: Palette.core(group.coreClass)
            )
            drawText(
                percent,
                x: summaryX,
                y: y + 18,
                width: summaryWidth,
                font: Fonts.coreSummary,
                color: .secondaryLabelColor
            )
            x = summaryX + summaryWidth + groupSpacing
        }
    }

    private func drawCoreBar(usage: Double, coreClass: CoreClass, rect: NSRect) {
        fillRounded(rect, radius: 1, color: .labelColor.withAlphaComponent(0.1))
        let fraction = clamp01(usage)
        let fillHeight = max(1, rect.height * fraction)
        let fillRect = NSRect(
            x: rect.minX,
            y: rect.maxY - fillHeight,
            width: rect.width,
            height: fillHeight
        )
        let hue = Palette.core(coreClass)
        fillRounded(
            fillRect,
            radius: min(1, fillHeight / 2),
            color: hue.withAlphaComponent(0.35 + 0.65 * fraction)
        )
        if usage >= 0.85 {
            let outline = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 1, yRadius: 1)
            outline.lineWidth = 1
            NSColor.systemRed.withAlphaComponent(0.9).setStroke()
            outline.stroke()
        }
    }

    // MARK: Text helpers

    private func truncatedTail(_ text: String, font: NSFont, maxWidth: CGFloat) -> String {
        guard measure(text, font: font) > maxWidth, maxWidth > 0 else { return text }
        let ellipsis = "…"
        var chars = Array(text)
        while !chars.isEmpty {
            chars.removeLast()
            let candidate = String(chars) + ellipsis
            if measure(candidate, font: font) <= maxWidth { return candidate }
        }
        return ellipsis
    }

    private func middleTruncated(_ text: String, font: NSFont, maxWidth: CGFloat) -> String {
        guard measure(text, font: font) > maxWidth else { return text }
        let chars = Array(text)
        let ellipsis = "…"
        var keep = chars.count - 1
        while keep > 1 {
            let left = (keep + 1) / 2
            let candidate = String(chars.prefix(left)) + ellipsis + String(chars.suffix(keep - left))
            if measure(candidate, font: font) <= maxWidth { return candidate }
            keep -= 1
        }
        return ellipsis
    }

    private var secondaryLabel: String {
        switch model.sort {
        case .energy: return "能耗"
        case .disk: return "磁盘"
        case .wakeups: return "唤醒"
        default: return "线程"
        }
    }

    private func secondaryValue(for process: ProcessSample) -> String {
        switch model.sort {
        case .energy: return String(format: "%.2f W", process.energyWatts)
        case .disk: return Format.shortRate(process.diskTotal) + "/s"
        case .wakeups: return String(format: "%.0f", process.wakeups)
        default: return process.threads > 0 ? "\(process.threads)" : "—"
        }
    }

    // MARK: Tooltips

    private func scheduleToolTipSync() {
        guard !tooltipSyncScheduled else { return }
        tooltipSyncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.tooltipSyncScheduled = false
            self.installToolTips()
        }
    }

    private func installToolTips() {
        let rects = hoverTips.map(\.rect)
        if rects != installedTipRects {
            removeAllToolTips()
            installedTipTags = hoverTips.map { addToolTip($0.rect, owner: self, userData: nil) }
            installedTipRects = rects
        }
        // Text inside the same rectangles changes every tick (CPU %, core
        // load); refresh the tag -> string map without re-registering tooltips
        // with AppKit.
        tipByTag.removeAll(keepingCapacity: true)
        for (index, tag) in installedTipTags.enumerated() where index < hoverTips.count {
            tipByTag[tag] = hoverTips[index].tip
        }
    }

    func view(
        _ view: NSView,
        stringForToolTip tag: NSView.ToolTipTag,
        point: NSPoint,
        userData data: UnsafeMutableRawPointer?
    ) -> String {
        tipByTag[tag] ?? ""
    }
}
