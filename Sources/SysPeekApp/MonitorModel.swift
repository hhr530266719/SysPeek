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
            guard sort != oldValue, isExpanded else { return }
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
            guard topCount != oldValue, isExpanded else { return }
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
        configuration.scope = Self.scope(expanded: false, sort: .cpu, topCount: 8)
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
        let down = Format.shortRate(snapshot.network.received)
        let up = Format.shortRate(snapshot.network.sent)
        let read = Format.shortRate(snapshot.disk.readBytesPerSecond)
        let write = Format.shortRate(snapshot.disk.writeBytesPerSecond)
        // Three parts, rendered into a two-row template image by the status
        // item: CPU and memory as two labelled rows on the left, network and
        // disk on the right. Rates use the shared ≤4-character formatter so
        // the fixed-width status item never jitters.
        return "\(cpu)/\(memory)\n↓\(down) ↑\(up)\nR\(read) W\(write)"
    }

    func start() {
        // Baseline pass runs on the engine queue so the main thread is not
        // blocked during launch. The first published snapshot arrives at
        // ~0.4 s with real rates; the status item shows only its icon until then.
        engine.primeAsync()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.engine.sampleNowAsync()
        }
        engine.start()
    }

    /// Stops the sampling timer when the app is terminating.
    func stop() {
        engine.stop()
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

        let scope = Self.scope(expanded: expanded, sort: sort, topCount: topCount)
        engine.updateScope { current in current = scope }
        if expanded {
            engine.updateInterval(interval, leeway: min(0.25, interval / 4))
            // Paint the latest known snapshot immediately, then let the first
            // full sample arrive on the engine queue: no main-thread stall
            // while the popover opens. The process/per-core baselines kept
            // while collapsed make that first sample accurate.
            refresh()
            engine.sampleNowAsync()
        } else {
            engine.updateInterval(Self.collapsedInterval, leeway: Self.collapsedLeeway)
            // Catch the menu bar up with the latest numbers right away instead
            // of waiting for the next collapsed tick.
            let title = Self.title(for: engine.latest)
            if title != lastTitle {
                lastTitle = title
                lastTitleUpdate = Date()
                onMenuBarTitleChange?(title)
            }
        }
    }

    private static func scope(expanded: Bool, sort: ProcessSort, topCount: Int) -> SamplingScope {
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
        scope.topProcessCount = expanded ? topCount : 0
        scope.processSort = sort
        // While collapsed, keep lightweight baselines for processes and
        // per-core ticks so expanding starts from real rates instead of a
        // first frame of zeros or a stale since-boot average.
        scope.processBaseline = !expanded
        scope.perCoreBaseline = !expanded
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

    deinit {
        engine.stop()
    }

    func openActivityMonitor() {
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}
