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
        static let coreLabel = NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .regular)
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
        let thermalY: CGFloat?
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
    private var isDraggingVolume = false

    private static let intervalValues: [Double] = [0.5, 1.0, 2.0, 5.0]

    private var lastHeight: CGFloat = 0
    private var hoverTips: [HoverTip] = []
    private var tipByTag: [NSView.ToolTipTag: String] = [:]
    private var installedTipTags: [NSView.ToolTipTag] = []
    private var installedTipRects: [NSRect] = []
    private var tooltipSyncScheduled = false

    private struct MeasureKey: Hashable {
        let text: String
        let font: NSFont
    }

    private struct AttributeKey: Hashable {
        let font: NSFont
        let color: NSColor
    }

    private var measureCache: [MeasureKey: CGFloat] = [:]
    private var attributesCache: [AttributeKey: [NSAttributedString.Key: Any]] = [:]
    private var cachedGeometry: Geometry?
    private var accessibilityElementCache: [NSAccessibilityElement] = []
    private var hoveredProcessIndex: Int?
    private var selectedProcessIndex: Int?
    private var selectedIdentity: (pid: Int32, start: UInt64)?
    private var contextProcess: ProcessSample?
    private var trackingArea: NSTrackingArea?

    private var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private func resolvedColor(_ color: NSColor) -> NSColor {
        var resolved = color
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB) ?? color
        }
        return resolved
    }

    /// Semantic system colours (green, cyan, orange, yellow) fall well below
    /// WCAG contrast on the light panel background. In light appearance they
    /// are darkened towards black; dark appearance resolves them unchanged.
    private func readable(_ color: NSColor) -> NSColor {
        let base = resolvedColor(color)
        guard !isDarkAppearance else { return base }
        return base.blended(withFraction: 0.42, of: .black) ?? base
    }

    private func memoryPressureTint(_ pressure: MemoryPressure) -> NSColor {
        switch pressure {
        case .normal: return .labelColor
        case .warning: return .systemOrange
        case .critical: return .systemRed
        case .unknown: return .secondaryLabelColor
        }
    }

    private func thermalStateTint(_ state: ThermalState) -> NSColor {
        switch state {
        case .nominal: return .secondaryLabelColor
        case .fair: return .systemOrange
        case .serious, .critical: return .systemRed
        case .unknown: return .secondaryLabelColor
        }
    }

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
        volumeSlider.focusRingType = .default
        volumeSlider.isEnabled = false
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeSliderChanged(_:))
        volumeSlider.setAccessibilityLabel("音量")
        addSubview(volumeSlider)
        configureSymbolButton(
            muteButton,
            symbol: "speaker.slash.fill",
            fallbackTitle: "🔇",
            tooltip: "静音",
            action: #selector(toggleMute(_:))
        )
        sortPopup.setAccessibilityLabel("进程排序")
        intervalPopup.setAccessibilityLabel("采样间隔")
        setAccessibilityElement(false)
        setAccessibilityRole(.group)
        setAccessibilityLabel("SysPeek 监控面板")
        volumeController.onChange = { [weak self] state in
            guard let self else { return }
            if self.isDraggingVolume {
                // Don't yank the slider back to a stale polled value mid-drag.
                self.volumeState.available = state.available
                self.volumeState.muted = state.muted
                self.volumeState.backend = state.backend
                self.volumeState.deviceName = state.deviceName
            } else {
                self.volumeState = state
            }
            self.updateVolumeControls()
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
        popup.focusRingType = .default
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
        button.focusRingType = .default
        button.toolTip = tooltip
        button.setAccessibilityLabel(tooltip)
        button.target = self
        button.action = action
        addSubview(button)
    }

    override var acceptsFirstResponder: Bool { true }

    // The panel can open while another app is active; let the first click
    // select a process row (or open its context menu) instead of only
    // activating the window.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: Process row interaction

    private var processRowStep: CGFloat {
        Metrics.processRowHeight + Metrics.processSpacing
    }

    private func processIndex(at point: NSPoint) -> Int? {
        let snapshot = model.render.snapshot
        guard !snapshot.processes.isEmpty else { return nil }
        guard point.x >= Metrics.padding, point.x <= Metrics.width - Metrics.padding else { return nil }
        let geometry = cachedGeometry ?? makeGeometry(snapshot: snapshot)
        let dy = point.y - geometry.processRowsY
        guard dy >= 0 else { return nil }
        let index = Int(dy / processRowStep)
        guard index >= 0, index < snapshot.processes.count else { return nil }
        let offsetInRow = dy - CGFloat(index) * processRowStep
        guard offsetInRow <= Metrics.processRowHeight else { return nil }
        return index
    }

    override func mouseMoved(with event: NSEvent) {
        let index = processIndex(at: convert(event.locationInWindow, from: nil))
        if index != hoveredProcessIndex {
            hoveredProcessIndex = index
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredProcessIndex != nil {
            hoveredProcessIndex = nil
            needsDisplay = true
        }
    }

    private func selectProcess(at index: Int, in processes: [ProcessSample]) {
        selectedProcessIndex = index
        let process = processes[index]
        selectedIdentity = (process.pid, process.startToken)
    }

    /// Follows the selected process across refreshes when the ranking changes,
    /// instead of keeping whatever process moved into the old row index.
    private func syncSelectedProcess() {
        let processes = model.render.snapshot.processes
        guard let identity = selectedIdentity else {
            selectedProcessIndex = nil
            return
        }
        if let index = processes.firstIndex(where: { $0.pid == identity.pid && $0.startToken == identity.start }) {
            selectedProcessIndex = index
        } else {
            selectedIdentity = nil
            selectedProcessIndex = nil
        }
    }

    private func selectedProcess(in processes: [ProcessSample]) -> ProcessSample? {
        guard let identity = selectedIdentity else { return nil }
        return processes.first { $0.pid == identity.pid && $0.startToken == identity.start }
    }

    override func mouseDown(with event: NSEvent) {
        if let index = processIndex(at: convert(event.locationInWindow, from: nil)) {
            let processes = model.render.snapshot.processes
            guard index < processes.count else { return }
            selectProcess(at: index, in: processes)
            window?.makeFirstResponder(self)
            needsDisplay = true
        } else {
            super.mouseDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let location = convert(event.locationInWindow, from: nil)
        guard let index = processIndex(at: location) else { return nil }
        let processes = model.render.snapshot.processes
        guard index < processes.count else { return nil }
        let process = processes[index]
        selectProcess(at: index, in: processes)
        contextProcess = process
        needsDisplay = true

        let menu = NSMenu()
        menu.addItem(withTitle: "复制 PID (\(process.pid))", action: #selector(copyProcessPID(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "复制名称", action: #selector(copyProcessName(_:)), keyEquivalent: "")
        let pathItem = menu.addItem(withTitle: "复制路径", action: #selector(copyProcessPath(_:)), keyEquivalent: "")
        pathItem.isEnabled = !process.path.isEmpty
        menu.addItem(.separator())
        menu.addItem(withTitle: "在活动监视器中打开", action: #selector(openActivityMonitorFromMenu(_:)), keyEquivalent: "")
        for item in menu.items {
            item.target = self
        }
        return menu
    }

    @objc private func copyProcessPID(_ sender: Any?) {
        guard let process = contextProcess else { return }
        copyToPasteboard(String(process.pid))
    }

    @objc private func copyProcessName(_ sender: Any?) {
        guard let process = contextProcess else { return }
        copyToPasteboard(process.name)
    }

    @objc private func copyProcessPath(_ sender: Any?) {
        guard let process = contextProcess, !process.path.isEmpty else { return }
        copyToPasteboard(process.path)
    }

    @objc private func openActivityMonitorFromMenu(_ sender: Any?) {
        model.openActivityMonitor()
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "c" {
            if let process = selectedProcess(in: model.render.snapshot.processes) {
                let path = process.path
                copyToPasteboard(path.isEmpty ? "\(process.pid) \(process.name)" : "\(process.pid) \(process.name) \(path)")
                return
            }
        }
        super.keyDown(with: event)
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
        cachedGeometry = geometry
        applyControlFrames(geometry)
        syncControlSelections()
        syncSelectedProcess()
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
            if !isDraggingVolume {
                volumeSlider.doubleValue = volumeState.value
            }
        } else {
            isDraggingVolume = false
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
        let coreGridHeight = snapshot.cpu.perCore.isEmpty
            ? 0
            : 4 + coreGridLayout(values: snapshot.cpu.perCore, classes: snapshot.cpu.perCoreClass).height
        let cpuHeight = Metrics.cpuSectionHeight + coreGridHeight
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
        let thermalY: CGFloat?
        if hasBattery || hasThermal {
            powerY = y
            if hasThermal {
                thermalY = hasBattery ? y + 16 + 5 + Metrics.captionHeight + 5 : y
            } else {
                thermalY = nil
            }
            y += Self.powerSectionHeight(hasBattery: hasBattery, hasThermal: hasThermal) + Metrics.sectionSpacing
        } else {
            powerY = nil
            thermalY = nil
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
            thermalY: thermalY,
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
        let geometry = cachedGeometry ?? makeGeometry(snapshot: snapshot)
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

    override func accessibilityChildren() -> [Any]? {
        var elements = super.accessibilityChildren() ?? []
        let snapshot = model.render.snapshot
        guard snapshot.system.chip.isEmpty == false || snapshot.cpu.coreCount > 0 else {
            return elements
        }
        let geometry = cachedGeometry ?? makeGeometry(snapshot: snapshot)
        let contentWidth = Metrics.width - Metrics.padding * 2
        let window = self.window
        var summaries: [NSAccessibilityElement] = []

        // AX clients keep references to these elements between queries, so
        // they must stay alive for as long as the view does (ephemeral
        // NSAccessibilityElement instances resolve as invalid UI elements).
        func add(
            _ rect: NSRect,
            label: String,
            value: String,
            role: NSAccessibility.Role = .staticText
        ) {
            let index = summaries.count
            let element: NSAccessibilityElement
            if index < accessibilityElementCache.count {
                element = accessibilityElementCache[index]
            } else {
                element = NSAccessibilityElement()
                accessibilityElementCache.append(element)
            }
            element.setAccessibilityParent(self)
            element.setAccessibilityRole(role)
            element.setAccessibilityLabel(label)
            element.setAccessibilityValue(value)
            var frame = rect
            if let window {
                frame = window.convertToScreen(convert(rect, to: nil))
            }
            element.setAccessibilityFrame(frame)
            summaries.append(element)
        }

        let cpu = snapshot.cpu
        add(
            NSRect(x: Metrics.padding, y: geometry.cpuY, width: contentWidth, height: 16),
            label: "CPU",
            value: String(
                format: "%.1f%%，用户 %.1f%%，系统 %.1f%%，负载 %.2f",
                cpu.usage * 100, cpu.user * 100, cpu.system * 100, cpu.loadAverage1
            )
        )
        let memory = snapshot.memory
        add(
            NSRect(x: Metrics.padding, y: geometry.memoryY, width: contentWidth, height: 16),
            label: "内存",
            value: "已用 \(Format.bytes(memory.used))，共 \(Format.bytes(memory.total))，压力 \(memory.pressure.label)"
        )
        if let gpuY = geometry.gpuY {
            let gpu = snapshot.gpu
            add(
                NSRect(x: Metrics.padding, y: gpuY, width: contentWidth, height: 16),
                label: "GPU",
                value: "使用率 \(Format.percent(gpu.utilization, decimals: 1))，显存 \(Format.bytes(gpu.memoryInUse))"
            )
        }
        add(
            NSRect(x: Metrics.padding, y: geometry.ioY, width: contentWidth, height: 16),
            label: "网络",
            value: "下行 \(Format.rate(snapshot.network.received))，上行 \(Format.rate(snapshot.network.sent))"
        )
        add(
            NSRect(x: Metrics.padding, y: geometry.ioY + 21, width: contentWidth, height: 16),
            label: "磁盘",
            value: "读取 \(Format.rate(snapshot.disk.readBytesPerSecond))，写入 \(Format.rate(snapshot.disk.writeBytesPerSecond))"
        )
        if let powerY = geometry.powerY, snapshot.battery.isPresent {
            let battery = snapshot.battery
            add(
                NSRect(x: Metrics.padding, y: powerY, width: contentWidth, height: 16),
                label: "电池",
                value: "\(battery.percentage)%，\(batteryStateLabel(battery))，健康 \(Format.percent(battery.healthFraction, decimals: 1))"
            )
        }
        if let thermalY = geometry.thermalY {
            let thermal = snapshot.thermal
            var parts: [String] = []
            if let cpuTemp = thermal.cpuTemperature { parts.append("CPU \(Format.celsius(cpuTemp))") }
            if let gpuTemp = thermal.gpuTemperature { parts.append("GPU \(Format.celsius(gpuTemp))") }
            if let batteryTemp = thermal.batteryTemperature ?? snapshot.battery.temperature {
                parts.append("电池 \(Format.celsius(batteryTemp))")
            }
            parts.append("热压力 \(thermal.state.label)")
            add(
                NSRect(x: Metrics.padding, y: thermalY, width: contentWidth, height: 16),
                label: "温度",
                value: parts.joined(separator: "，")
            )
        }
        for (index, process) in snapshot.processes.enumerated() {
            let rowY = geometry.processRowsY + CGFloat(index) * processRowStep
            add(
                NSRect(
                    x: Metrics.padding,
                    y: rowY,
                    width: contentWidth,
                    height: Metrics.processRowHeight
                ),
                label: process.name,
                value: String(
                    format: "CPU %.1f%%，内存 %@，PID %d",
                    process.cpu, Format.bytes(process.memory), process.pid
                )
            )
        }
        return elements + summaries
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
            color: .secondaryLabelColor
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
            timestamps: history.timestamps,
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
        drawMetricRow(
            title: "内存",
            value: memory.usedFraction,
            tint: Palette.color(for: Gauge.severity(forMemory: memory.pressure)),
            y: y
        )
        y += 16 + 4
        drawSparkline(
            values: history.memory,
            timestamps: history.timestamps,
            in: NSRect(x: Metrics.padding, y: y, width: Metrics.width - Metrics.padding * 2, height: 18),
            tint: .systemTeal,
            normalized: true
        )
        y += 18 + 4

        let contentStartX = Metrics.padding + Metrics.labelWidth + 8
        var x = contentStartX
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
        let pressureTint = memoryPressureTint(memory.pressure)
        let pressureWidth = captionWidth(label: "压力", value: pressureValue)
        drawCaption(
            label: "压力",
            value: pressureValue,
            tint: pressureTint,
            x: Metrics.width - Metrics.padding - pressureWidth,
            y: y
        )
        y += Metrics.captionHeight + 4

        x = contentStartX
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

        let contentStartX = Metrics.padding + Metrics.labelWidth + 8
        let contentRight = Metrics.width - Metrics.padding

        // Lay out the right-hand media-engine status first so the left-hand
        // captions can fit (or drop/truncate) into the space that remains.
        var leftLimit = contentRight
        if media.available {
            let value: String
            var tint: NSColor = .labelColor
            if !media.decoderReporting {
                value = "不可读"
                tint = .secondaryLabelColor
            } else if media.isHardwareDecoding {
                value = "硬解中 " + Format.rate(media.decoderBytesPerSecond)
                tint = .systemGreen
            } else {
                value = "空闲"
                tint = .secondaryLabelColor
            }
            let tip = media.decoderReporting
                ? "IOReport 解码器流量：空闲时为 0，硬解时为数 GB/s"
                : "此机型（M5）的 IOReport 不产出 AVD 解码器计数器；“不可读”不代表空闲，可看独立进程 VTDecoderXPCService 是否在耗 CPU"
            let width = captionWidth(label: "媒体引擎", value: value)
            let mediaX = contentRight - width
            drawCaption(
                label: "媒体引擎",
                value: value,
                tint: tint,
                x: mediaX,
                y: y,
                tooltip: tip
            )
            leftLimit = mediaX - 10
        }

        var items: [(label: String, value: String)] = [
            ("显存", Format.bytes(gpu.memoryInUse)),
            ("渲染器", Format.percent(gpu.rendererUtilization)),
        ]
        if gpu.tilerUtilization > 0.005 {
            items.append(("Tiler", Format.percent(gpu.tilerUtilization)))
        }
        if media.available, media.gpuWatts > 0.005 {
            items.append(("3D 功耗", Format.watts(media.gpuWatts)))
        }
        if media.available, media.mediaEngineWatts > 0.005 {
            items.append(("媒体功耗", Format.watts(media.mediaEngineWatts)))
        }

        var x = contentStartX
        for (index, item) in items.enumerated() {
            let gap: CGFloat = index == 0 ? 0 : 12
            let available = leftLimit - (x + gap)
            let width = drawCaption(label: item.label, value: item.value, x: x + gap, y: y, maxWidth: available)
            if width <= 0 { break }
            x += gap + width
            if x >= leftLimit { break }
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
            color: readable(.systemGreen)
        ) + 8
        _ = drawInlineValue(
            "↑ " + Format.rate(network.sent),
            x: x,
            y: y + 1,
            font: Fonts.mono,
            color: readable(.systemBlue)
        )
        drawSparkline(
            values: history.networkDown,
            timestamps: history.timestamps,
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
            color: readable(.systemCyan)
        ) + 8
        _ = drawInlineValue(
            "W " + Format.rate(disk.writeBytesPerSecond),
            x: x,
            y: y + 1,
            font: Fonts.mono,
            color: readable(.systemPurple)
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
            let remainingLabel = battery.isCharging ? "充满" : "剩余"
            let remainingWidth = captionWidth(label: remainingLabel, value: remaining)
            let stateValue = String(format: "%+.1f W", battery.watts)
            let stateLabel = batteryStateLabel(battery)
            let stateWidth = captionWidth(label: stateLabel, value: stateValue)
            let remainingX = Metrics.width - Metrics.padding - remainingWidth
            drawCaption(label: remainingLabel, value: remaining, tint: .secondaryLabelColor, x: remainingX, y: y + 2)
            drawCaption(
                label: stateLabel,
                value: stateValue,
                x: remainingX - 8 - stateWidth,
                y: y + 2
            )
            y += 16 + 5

            let contentStartX = Metrics.padding + Metrics.labelWidth + 8
            var x = contentStartX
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
                    tint: Palette.color(for: Gauge.severity(forHealth: battery.healthFraction)),
                    x: x,
                    y: y
                ) + 12
            }
            if !battery.condition.isEmpty {
                x += drawCaption(
                    label: "状态",
                    value: battery.condition,
                    tint: battery.condition == "正常" ? .labelColor : .systemOrange,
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
            let contentRight = Metrics.width - Metrics.padding
            let stateValue = thermal.state.label
            let stateWidth = captionWidth(label: "热压力", value: stateValue)
            let stateX = contentRight - stateWidth
            drawCaption(
                label: "热压力",
                value: stateValue,
                tint: thermalStateTint(thermal.state),
                x: stateX,
                y: y
            )
            // Fit the left-hand readings into the space left of 热压力 so a
            // multi-fan list truncates instead of overlapping the right side.
            let leftLimit = stateX - 10
            var items: [(label: String, value: String)] = []
            if let cpu = thermal.cpuTemperature {
                items.append(("CPU", Format.celsius(cpu)))
            }
            if let gpu = thermal.gpuTemperature {
                items.append(("GPU", Format.celsius(gpu)))
            }
            if let batteryTemperature = thermal.batteryTemperature ?? battery.temperature {
                items.append(("电池", Format.celsius(batteryTemperature)))
            }
            if !thermal.fanRPMs.isEmpty {
                let fans = thermal.fanRPMs.map(String.init).joined(separator: "/") + " RPM"
                items.append(("风扇", fans))
            }
            var x = Metrics.padding + Metrics.labelWidth + 8
            for (index, item) in items.enumerated() {
                let gap: CGFloat = index == 0 ? 0 : 12
                let available = leftLimit - (x + gap)
                let width = drawCaption(label: item.label, value: item.value, x: x + gap, y: y, maxWidth: available)
                if width <= 0 { break }
                x += gap + width
                if x >= leftLimit { break }
            }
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
        if let type = NSApp.currentEvent?.type {
            if type == .leftMouseDown || type == .leftMouseDragged {
                isDraggingVolume = true
            } else if type == .leftMouseUp {
                isDraggingVolume = false
            }
        }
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
            color: .secondaryLabelColor
        )

        let contentWidth = Metrics.width - Metrics.padding * 2
        let cpuWidth: CGFloat = 44
        let memoryWidth: CGFloat = 58
        let secondaryLabelWidth: CGFloat = 58
        let gap: CGFloat = 6
        let nameWidth = contentWidth - cpuWidth - memoryWidth - secondaryLabelWidth - gap * 3

        y = geometry.processColumnsY
        var x = Metrics.padding
        drawText(
            "名称",
            x: x,
            y: y,
            width: nameWidth,
            font: Fonts.header,
            color: .secondaryLabelColor
        )
        x += nameWidth + gap
        drawText(
            "CPU",
            x: x,
            y: y,
            width: cpuWidth,
            font: Fonts.header,
            color: .secondaryLabelColor,
            alignment: .right
        )
        x += cpuWidth + gap
        drawText(
            "内存",
            x: x,
            y: y,
            width: memoryWidth,
            font: Fonts.header,
            color: .secondaryLabelColor,
            alignment: .right
        )
        x += memoryWidth + gap
        drawText(
            secondaryLabel,
            x: x,
            y: y,
            width: secondaryLabelWidth,
            font: Fonts.header,
            color: .secondaryLabelColor,
            alignment: .right
        )

        y = geometry.processRowsY
        for (index, process) in snapshot.processes.enumerated() {
            let rowRect = NSRect(
                x: Metrics.padding - 4,
                y: y - 1,
                width: contentWidth + 8,
                height: Metrics.processRowHeight
            )
            if selectedProcessIndex == index {
                fillRounded(rowRect, radius: 4, color: readable(.controlAccentColor).withAlphaComponent(0.16))
            } else if hoveredProcessIndex == index {
                fillRounded(rowRect, radius: 4, color: NSColor.labelColor.withAlphaComponent(isDarkAppearance ? 0.10 : 0.07))
            }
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
                    tip: process.path.isEmpty
                        ? "PID \(process.pid) · \(process.name)"
                        : "PID \(process.pid) · \(process.path)"
                )
            )

            x = Metrics.padding + nameWidth + gap
            drawText(
                String(format: "%.1f%%", process.cpu),
                x: x,
                y: y + 1,
                width: cpuWidth,
                font: Fonts.mono,
                color: process.cpu >= 20 ? readable(.systemOrange) : .labelColor,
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
                width: secondaryLabelWidth,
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
                color: readable(.systemOrange)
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
        let key = MeasureKey(text: text, font: font)
        if let cached = measureCache[key] { return cached }
        let width = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        if measureCache.count > 4096 { measureCache.removeAll(keepingCapacity: true) }
        measureCache[key] = width
        return width
    }

    private func attributes(font: NSFont, color: NSColor) -> [NSAttributedString.Key: Any] {
        let key = AttributeKey(font: font, color: color)
        if let cached = attributesCache[key] { return cached }
        let value: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        if attributesCache.count > 1024 { attributesCache.removeAll(keepingCapacity: true) }
        attributesCache[key] = value
        return value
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
        var drawX = x
        switch alignment {
        case .right:
            drawX = x + width - measure(text, font: font)
        case .center:
            drawX = x + (width - measure(text, font: font)) / 2
        default:
            break
        }
        string.draw(at: NSPoint(x: drawX, y: y), withAttributes: attributes(font: font, color: color))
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
        tint: NSColor = .labelColor,
        x: CGFloat,
        y: CGFloat,
        maxWidth: CGFloat? = nil,
        tooltip: String? = nil
    ) -> CGFloat {
        let labelWidth = measure(label, font: Fonts.captionLabel)
        let labelPart = labelWidth + 3
        var displayValue = value
        var valueWidth = measure(value, font: Fonts.captionValue)
        if let maxWidth {
            let available = maxWidth - labelPart
            guard available >= 10 else { return 0 }
            if valueWidth > available {
                displayValue = truncatedTail(value, font: Fonts.captionValue, maxWidth: available)
                valueWidth = measure(displayValue, font: Fonts.captionValue)
            }
        }
        drawText(
            label,
            x: x,
            y: y,
            width: labelWidth + 1,
            font: Fonts.captionLabel,
            color: .secondaryLabelColor
        )
        drawText(
            displayValue,
            x: x + labelPart,
            y: y,
            width: valueWidth + 1,
            font: Fonts.captionValue,
            color: readable(tint)
        )
        let width = labelPart + valueWidth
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
        fillRounded(rect, radius: radius, color: .labelColor.withAlphaComponent(isDarkAppearance ? 0.12 : 0.16))
        let fraction = clamp01(value)
        guard fraction > 0 else { return }
        let width = max(1, rect.width * fraction)
        let fillRect = NSRect(x: rect.minX, y: rect.minY, width: width, height: rect.height)
        fillRounded(
            fillRect,
            radius: min(radius, width / 2),
            color: readable(tint ?? Palette.usage(value))
        )
    }

    private func drawSparkline(
        values: [Double],
        timestamps: [Date] = [],
        in rect: NSRect,
        tint: NSColor,
        normalized: Bool
    ) {
        guard values.count > 1 else { return }
        let hasTime = timestamps.count == values.count
            && (timestamps.last?.timeIntervalSince(timestamps[0]) ?? 0) > 0.001
        let startTime = timestamps.first?.timeIntervalSinceReferenceDate ?? 0
        let timeSpan = (timestamps.last?.timeIntervalSinceReferenceDate ?? 0) - startTime
        // Use a stable "nice" ceiling for raw series so the network curve keeps
        // one scale across frames instead of renormalising every sample.
        let peak = normalized ? 1 : niceCeiling(max(values.max() ?? 0, 1))
        let path = NSBezierPath()
        path.lineWidth = 1.3
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        for (index, value) in values.enumerated() {
            let fraction: Double
            if hasTime {
                fraction = (timestamps[index].timeIntervalSinceReferenceDate - startTime) / timeSpan
            } else {
                fraction = Double(index) / Double(values.count - 1)
            }
            let x = rect.minX + rect.width * CGFloat(min(1, max(0, fraction)))
            let ratio = min(1, max(0, normalized ? value : value / peak))
            let y = rect.minY + rect.height * (1 - CGFloat(ratio)) * 0.9 + 1
            if index == 0 {
                path.move(to: NSPoint(x: x, y: y))
            } else {
                path.line(to: NSPoint(x: x, y: y))
            }
        }
        readable(tint).withAlphaComponent(0.9).setStroke()
        path.stroke()
    }

    private func niceCeiling(_ value: Double) -> Double {
        guard value > 0, value.isFinite else { return 1 }
        let exponent = floor(log10(value))
        let base = pow(10, exponent)
        let scaled = value / base
        let nice: Double
        if scaled <= 1 { nice = 1 } else if scaled <= 2 { nice = 2 } else if scaled <= 5 { nice = 5 } else { nice = 10 }
        return nice * base
    }

    private struct CoreGridLayout {
        struct Item {
            let label: String
            let coreClass: CoreClass
            let index: Int
            let value: Double
            let x: CGFloat
            let y: CGFloat
            let width: CGFloat
        }

        struct Summary {
            let coreClass: CoreClass
            let percent: String
            let x: CGFloat
            let y: CGFloat
            let width: CGFloat
        }

        let items: [Item]
        let summaries: [Summary]
        let height: CGFloat
    }

    /// Responsive core-bar layout: every group gets a uniform item width and,
    /// when the terminal-like panel is too narrow for all cores in one row,
    /// wraps into multiple rows (or stacks groups) instead of clipping.
    private func coreGridLayout(values: [Double], classes: [CoreClass]) -> CoreGridLayout {
        let resolved = classes.count == values.count
            ? classes
            : [CoreClass](repeating: .unknown, count: values.count)
        let groups = CoreTopology.group(values, by: resolved)
        guard !groups.isEmpty else { return CoreGridLayout(items: [], summaries: [], height: 0) }

        let contentWidth = Metrics.width - Metrics.padding * 2
        let barWidth: CGFloat = 8
        let itemSpacing: CGFloat = 2
        let rowGap: CGFloat = 6
        let groupGap: CGFloat = 12
        let summaryGap: CGFloat = 8
        let blockHeight: CGFloat = 30

        struct GroupPlan {
            let coreClass: CoreClass
            let entries: [(label: String, index: Int, value: Double)]
            let itemWidth: CGFloat
            let summaryWidth: CGFloat
            let percent: String
            let columns: Int
            let rows: Int
            let width: CGFloat
        }

        var plans: [GroupPlan] = []
        for group in groups {
            let entries = group.items.enumerated().map { ordinal, item in
                (label: "\(group.coreClass.shortLabel)\(ordinal)", index: item.index, value: item.value)
            }
            let itemWidth = max(
                barWidth,
                entries.map { measure($0.label, font: Fonts.coreLabel) }.max() ?? barWidth
            )
            let average = group.items.map(\.value).reduce(0, +) / Double(max(1, group.items.count))
            let percent = Format.percent(average, decimals: 0)
            let summaryWidth = max(
                measure(group.coreClass.shortLabel, font: Fonts.coreSummaryBold),
                measure(percent, font: Fonts.coreSummary)
            )
            let itemsArea = max(1, contentWidth - summaryGap - summaryWidth)
            let maxColumns = max(1, Int((itemsArea + itemSpacing) / (itemWidth + itemSpacing)))
            let columns = min(entries.count, maxColumns)
            let visibleColumns = min(entries.count, columns)
            let itemsWidth = CGFloat(visibleColumns) * itemWidth
                + CGFloat(max(0, visibleColumns - 1)) * itemSpacing
            let rows = (entries.count + columns - 1) / columns
            let width = min(contentWidth, itemsWidth + summaryGap + summaryWidth)
            plans.append(GroupPlan(
                coreClass: group.coreClass,
                entries: entries,
                itemWidth: itemWidth,
                summaryWidth: summaryWidth,
                percent: percent,
                columns: columns,
                rows: rows,
                width: width
            ))
        }

        var items: [CoreGridLayout.Item] = []
        var summaries: [CoreGridLayout.Summary] = []
        var cursorX: CGFloat = 0
        var cursorY: CGFloat = 0
        var rowHeight: CGFloat = 0
        for plan in plans {
            if cursorX > 0, cursorX + plan.width > contentWidth {
                cursorX = 0
                cursorY += rowHeight + groupGap
                rowHeight = 0
            }
            let groupX = Metrics.padding + cursorX
            let visibleColumns = min(plan.entries.count, plan.columns)
            let itemsWidth = CGFloat(visibleColumns) * plan.itemWidth
                + CGFloat(max(0, visibleColumns - 1)) * itemSpacing
            for (index, entry) in plan.entries.enumerated() {
                let row = index / plan.columns
                let column = index % plan.columns
                let x = groupX + CGFloat(column) * (plan.itemWidth + itemSpacing)
                let y = cursorY + CGFloat(row) * (blockHeight + rowGap)
                items.append(CoreGridLayout.Item(
                    label: entry.label,
                    coreClass: plan.coreClass,
                    index: entry.index,
                    value: entry.value,
                    x: x,
                    y: y,
                    width: plan.itemWidth
                ))
            }
            summaries.append(CoreGridLayout.Summary(
                coreClass: plan.coreClass,
                percent: plan.percent,
                x: groupX + itemsWidth + summaryGap,
                y: cursorY,
                width: plan.summaryWidth
            ))
            cursorX += plan.width + groupGap
            rowHeight = max(
                rowHeight,
                CGFloat(plan.rows) * blockHeight + CGFloat(plan.rows - 1) * rowGap
            )
        }
        return CoreGridLayout(items: items, summaries: summaries, height: cursorY + rowHeight)
    }

    private func drawCoreGrid(values: [Double], classes: [CoreClass], y startY: CGFloat) {
        let layout = coreGridLayout(values: values, classes: classes)
        let barWidth: CGFloat = 8
        let barHeight: CGFloat = 20
        for item in layout.items {
            let barX = item.x + (item.width - barWidth) / 2
            drawCoreBar(
                usage: item.value,
                coreClass: item.coreClass,
                rect: NSRect(x: barX, y: startY + item.y, width: barWidth, height: barHeight)
            )
            drawText(
                item.label,
                x: item.x,
                y: startY + item.y + barHeight + 1,
                width: item.width,
                font: Fonts.coreLabel,
                color: .secondaryLabelColor,
                alignment: .center
            )
            let ordinal = item.label.dropFirst()
            let tip = "\(item.coreClass.label) \(ordinal)（逻辑 CPU \(item.index)）：\(Format.percent(item.value, decimals: 1))"
            hoverTips.append(
                HoverTip(
                    rect: NSRect(x: item.x, y: startY + item.y, width: item.width, height: 30),
                    tip: tip
                )
            )
        }
        for summary in layout.summaries {
            drawText(
                summary.coreClass.shortLabel,
                x: summary.x,
                y: startY + summary.y + 8,
                width: summary.width,
                font: Fonts.coreSummaryBold,
                color: readable(Palette.core(summary.coreClass))
            )
            drawText(
                summary.percent,
                x: summary.x,
                y: startY + summary.y + 18,
                width: summary.width,
                font: Fonts.coreSummary,
                color: .secondaryLabelColor
            )
        }
    }

    private func drawCoreBar(usage: Double, coreClass: CoreClass, rect: NSRect) {
        fillRounded(rect, radius: 1, color: .labelColor.withAlphaComponent(isDarkAppearance ? 0.1 : 0.14))
        let fraction = clamp01(usage)
        let fillHeight = rect.height * fraction
        // A 0 % core draws only its track; a 1 pt coloured stub read as load.
        guard fillHeight >= 0.75 else { return }
        let fillRect = NSRect(
            x: rect.minX,
            y: rect.maxY - fillHeight,
            width: rect.width,
            height: fillHeight
        )
        let hue = readable(Palette.core(coreClass))
        fillRounded(
            fillRect,
            radius: min(1, fillHeight / 2),
            color: hue.withAlphaComponent(0.45 + 0.55 * fraction)
        )
        if usage >= 0.85 {
            let outline = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 1, yRadius: 1)
            outline.lineWidth = 1
            readable(.systemRed).withAlphaComponent(0.9).setStroke()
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
        guard measure(text, font: font) > maxWidth, maxWidth > 0 else { return text }
        let chars = Array(text)
        let ellipsis = "…"
        var low = 1
        var high = chars.count - 1
        var best = ellipsis
        while low <= high {
            let keep = (low + high) / 2
            let left = (keep + 1) / 2
            let candidate = String(chars.prefix(left)) + ellipsis + String(chars.suffix(keep - left))
            if measure(candidate, font: font) <= maxWidth {
                best = candidate
                low = keep + 1
            } else {
                high = keep - 1
            }
        }
        return best
    }

    private var secondaryLabel: String {
        switch model.sort {
        case .energy: return "能耗"
        case .disk: return "磁盘"
        case .wakeups: return "唤醒"
        case .pid: return "PID"
        default: return "线程"
        }
    }

    private func secondaryValue(for process: ProcessSample) -> String {
        switch model.sort {
        case .energy: return String(format: "%.2f W", process.energyWatts)
        case .disk: return Format.shortRate(process.diskTotal) + "/s"
        case .wakeups: return String(format: "%.0f", process.wakeups)
        case .pid: return "\(process.pid)"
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
