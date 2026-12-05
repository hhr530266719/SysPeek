import AppKit
import Combine
import Foundation
import SysPeekCore

/// Bridges the sampling engine into SwiftUI.
///
/// The engine does all its work on its own utility queue and calls back there;
/// this object only hops to the main actor to publish, so the UI never blocks
/// the sampler and the sampler never blocks the UI.
@MainActor
final class MonitorModel: ObservableObject {
    @Published private(set) var snapshot = Snapshot()
    @Published private(set) var history = MonitorEngine.History()
    @Published private(set) var statistics = MonitorEngine.Statistics()

    @Published var sort: ProcessSort = .cpu {
        didSet {
            guard sort != oldValue else { return }
            engine.updateScope { $0.processSort = self.sort }
        }
    }

    @Published var interval: Double = 1.0 {
        didSet {
            guard interval != oldValue else { return }
            engine.updateInterval(interval, leeway: min(0.25, interval / 4))
        }
    }

    @Published var topCount: Int = 8 {
        didSet {
            guard topCount != oldValue else { return }
            engine.updateScope { $0.topProcessCount = self.topCount }
        }
    }

    /// True while the popover is on screen.
    private(set) var isExpanded = false

    let engine: MonitorEngine
    private var cancellables = Set<AnyCancellable>()

    init() {
        var configuration = MonitorEngine.Configuration()
        configuration.interval = 1.0
        configuration.leeway = 0.15
        // Start collapsed: a closed menu bar only needs the two Mach calls that
        // produce the title.
        configuration.scope = Self.scope(expanded: false)
        configuration.historyCapacity = 120

        engine = MonitorEngine(configuration: configuration)

        engine.onUpdate = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refresh()
            }
        }

        // The engine is nothing but a queue and a timer, so it is safe to start
        // before NSApplication finishes launching. Doing it here means the menu
        // bar has live numbers the moment the icon appears.
        start()
    }

    var systemInfo: SystemInfo { snapshot.system }

    var menuBarTitle: String {
        let cpu = Int((snapshot.cpu.usage * 100).rounded())
        let memory = Int((snapshot.memory.usedFraction * 100).rounded())
        return "\(cpu)% \(memory)%"
    }

    func start() {
        // One throwaway pass so the first visible numbers are rates, not zeros,
        // then let the user see something immediately rather than after a tick.
        engine.prime()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.engine.sampleNow()
        }
        engine.start()
    }

    func refresh() {
        snapshot = engine.latest
        history = engine.history
        statistics = engine.statistics
    }

    /// The popover opening is the signal to start sampling everything; while it
    /// is closed SysPeek drops to two Mach calls and a slower cadence.
    func setExpanded(_ expanded: Bool) {
        guard expanded != isExpanded else { return }
        isExpanded = expanded

        let scope = Self.scope(expanded: expanded)
        engine.updateScope { current in current = scope }
        engine.updateInterval(expanded ? interval : max(3.0, interval))
        refresh()
    }

    private static func scope(expanded: Bool) -> SamplingScope {
        var scope = SamplingScope()
        scope.processes = expanded
        scope.processDetails = expanded
        scope.perCore = expanded
        scope.network = expanded
        scope.disk = expanded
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
