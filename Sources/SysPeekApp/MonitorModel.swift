import AppKit
import Foundation
import SysPeekCore

/// Bridges the sampling engine into the menu bar and popover.
///
/// The engine does all its work on its own utility queue and calls back there;
/// this object only hops to the main actor to publish, so the UI never blocks
/// the sampler and the sampler never blocks the UI.
///
/// Two display modes keep the app cheap:
///
/// * **Collapsed** (popover closed): only the menu bar text matters. The engine
///   samples CPU, memory, network and disk at a slow cadence, and the status
///   item is only touched when the rendered text actually changes. On macOS 27
///   a single `NSStatusItem` title update costs on the order of 10 ms of CPU
///   (it goes through MenuBarAgent), so skipping redundant updates matters far
///   more than the sampling itself.
/// * **Expanded** (popover open): full snapshots are published as one combined
///   `render` value, so a tick produces a single redraw instead of several.
@MainActor
final class MonitorModel {
    struct RenderState {
        var snapshot = Snapshot()
        var history = MonitorEngine.History()
        var statistics = MonitorEngine.Statistics()
    }

    /// Everything the popover draws, in one value.
    private(set) var render = RenderState()

    var snapshot: Snapshot { render.snapshot }
    var history: MonitorEngine.History { render.history }
    var statistics: MonitorEngine.Statistics { render.statistics }

    /// Invoked on the main actor whenever the status item text should change.
    var onMenuBarTitleChange: ((String) -> Void)?
    /// Invoked on the main actor whenever a new full render state is published
    /// while the popover is open.
    var onRenderChange: ((RenderState) -> Void)?

    var sort: ProcessSort = .cpu {
        didSet {
            guard sort != oldValue else { return }
            engine.updateScope { $0.processSort = self.sort }
            engine.sampleNowAsync()
        }
    }

    var interval: Double = 1.0 {
        didSet {
            guard interval != oldValue, isExpanded else { return }
            engine.updateInterval(interval, leeway: min(0.25, interval / 4))
        }
    }

    var topCount: Int = 8 {
        didSet {
            guard topCount != oldValue else { return }
            engine.updateScope { $0.topProcessCount = self.topCount }
            engine.sampleNowAsync()
        }
    }

    /// True while the popover is on screen.
    private(set) var isExpanded = false

    /// While the popover is closed only the menu bar numbers (CPU, memory,
    /// network, disk) are sampled, and there is no reason to wake up every
    /// second.
    static let collapsedInterval: TimeInterval = 3.0
    static let collapsedLeeway: TimeInterval = 0.25
    /// Keep the menu bar live while the popover is open, but don't update the
    /// status item faster than once a second (each update is a MenuBarAgent
    /// XPC round-trip, ~10–15 ms on macOS 27).
    private static let expandedTitleInterval: TimeInterval = 1.0
    let engine: MonitorEngine
    private var lastTitle = ""
    private var lastTitleUpdate = Date.distantPast

    init() {
        var configuration = MonitorEngine.Configuration()
        configuration.interval = Self.collapsedInterval
        configuration.leeway = Self.collapsedLeeway
        // Start collapsed: the menu bar title only needs CPU, memory, network
        // and disk rates.
        configuration.scope = Self.scope(expanded: false)
        configuration.historyCapacity = 120
        // Temperature moves slowly; a 5 s cadence trims HID IPC cost while the
        // popover is open without changing what the user perceives.
        configuration.thermalRefreshInterval = 5.0

        engine = MonitorEngine(configuration: configuration)

        engine.onUpdate = { [weak self] snapshot in
            Task { @MainActor [weak self] in
                self?.apply(snapshot)
            }
        }

        // The engine is nothing but a queue and a timer, so it is safe to start
        // before NSApplication finishes launching. Doing it here means the menu
        // bar has live numbers the moment the icon appears.
        start()
    }

    var systemInfo: SystemInfo { snapshot.system }

    var menuBarTitle: String { Self.title(for: snapshot) }

    static func title(for snapshot: Snapshot) -> String {
        let cpu = Int((snapshot.cpu.usage * 100).rounded())
        let memory = Int((snapshot.memory.usedFraction * 100).rounded())
        let down = compactRate(snapshot.network.received)
        let up = compactRate(snapshot.network.sent)
        let read = compactRate(snapshot.disk.readBytesPerSecond)
        let write = compactRate(snapshot.disk.writeBytesPerSecond)
        // Three parts, rendered into a two-row template image by the status
        // item: CPU and memory as two labelled rows on the left, network and
        // disk on the right.
        return "\(cpu)/\(memory)\n↓\(down) ↑\(up)\nR\(read) W\(write)"
    }

    /// Menu-bar rate formatter with at most four characters (e.g. 0, 512B,
    /// 2.2M, 77K, 999K). The status item reserves a fixed-width field for
    /// every rate, so the menu bar never jitters between 2 and 3 digits.
    private static func compactRate(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond >= 1 else { return "0" }
        let units = ["B", "K", "M", "G", "T"]
        var scaled = bytesPerSecond
        var index = 0
        while scaled >= 1024, index < units.count - 1 {
            scaled /= 1024
            index += 1
        }
        if index == 0 {
            if scaled >= 999.5, units.count > 1 {
                scaled /= 1024
                index = 1
            } else {
                return "\(Int(scaled.rounded()))B"
            }
        }
        if scaled >= 999.5, index < units.count - 1 {
            scaled /= 1024
            index += 1
        }
        let decimals = scaled < 9.95 ? 1 : 0
        return String(format: "%.\(decimals)f%@", scaled, units[index])
    }
    func start() {
        // One throwaway pass so the first visible numbers are rates, not zeros,
        // then let the user see something immediately rather than after a tick.
        engine.prime()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.engine.sampleNowAsync()
        }
        engine.start()
    }

    /// Receives every published snapshot on the main actor.
    private func apply(_ snapshot: Snapshot) {
        let now = Date()
        let title = Self.title(for: snapshot)
        // Update the menu bar while the popover is open too, throttled to at
        // most once a second so a 0.5 s sampling cadence cannot double the
        // MenuBarAgent XPC traffic.
        if title != lastTitle,
           !isExpanded || now.timeIntervalSince(lastTitleUpdate) >= Self.expandedTitleInterval {
            lastTitle = title
            lastTitleUpdate = now
            onMenuBarTitleChange?(title)
        }

        // While collapsed, nothing on screen depends on the detailed snapshot:
        // skip the history/statistics copies and the view update.
        guard isExpanded else { return }

        var state = RenderState()
        state.snapshot = snapshot
        state.history = engine.history
        state.statistics = engine.statistics
        render = state
        onRenderChange?(state)
    }

    func refresh() {
        var state = RenderState()
        state.snapshot = engine.latest
        state.history = engine.history
        state.statistics = engine.statistics
        render = state
        onRenderChange?(state)
    }

    /// The popover opening is the signal to start sampling everything; while it
    /// is closed SysPeek keeps only the menu bar figures and a slower cadence.
    func setExpanded(_ expanded: Bool) {
        guard expanded != isExpanded else { return }
        isExpanded = expanded

        let scope = Self.scope(expanded: expanded)
        engine.updateScope { current in current = scope }
        if expanded {
            engine.updateInterval(interval, leeway: min(0.25, interval / 4))
            // One synchronous pass (a few milliseconds) so the first paint has
            // every section and can be sized to fit before it is shown, instead
            // of resizing on every tick afterwards.
            _ = engine.sampleNow()
            refresh()
        } else {
            engine.updateInterval(Self.collapsedInterval, leeway: Self.collapsedLeeway)
            // Catch the menu bar up with the latest numbers right away instead
            // of waiting for the next collapsed tick.
            let title = Self.title(for: render.snapshot)
            if title != lastTitle {
                lastTitle = title
                lastTitleUpdate = Date()
                onMenuBarTitleChange?(title)
            }
        }
    }

    private static func scope(expanded: Bool) -> SamplingScope {
        var scope = SamplingScope()
        scope.processes = expanded
        scope.processDetails = expanded
        scope.perCore = expanded
        // Network and disk rates are part of the default menu bar title, so
        // keep sampling them while collapsed as well.
        scope.network = true
        scope.disk = true
        scope.battery = expanded
        scope.gpu = expanded
        scope.thermal = expanded
        scope.media = expanded
        scope.topProcessCount = expanded ? 8 : 0
        return scope
    }

    func resetHistory() {
        engine.clearHistory()
        refresh()
    }

    func quit() {
        engine.stop()
        NSApplication.shared.terminate(nil)
    }

    func openActivityMonitor() {
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}
