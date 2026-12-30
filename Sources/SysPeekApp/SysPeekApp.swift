import AppKit

/// Menu bar entry point.
///
/// The status item and popover are managed directly with AppKit. The popover
/// content is a single custom-drawn `NSView`, so the app does not link or
/// initialize SwiftUI at all.
@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusBar: StatusBarController?

    static func main() {
        terminateDuplicateInstance()
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        // Belt and braces: the bundled Info.plist sets LSUIElement, but this
        // also keeps a `swift run` invocation out of the Dock.
        application.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) {
            application.run()
        }
    }

    /// A single menu bar item and a single sampling engine: a second launch
    /// focuses the running instance and exits.
    private static func terminateDuplicateInstance() {
        let current = NSRunningApplication.current
        let identifier = Bundle.main.bundleIdentifier
        let executablePath = Bundle.main.executableURL?.resolvingSymlinksInPath().path
        let duplicate = NSWorkspace.shared.runningApplications.first { app in
            guard app.processIdentifier != current.processIdentifier else { return false }
            if let identifier, app.bundleIdentifier == identifier { return true }
            if let executablePath, app.executableURL?.resolvingSymlinksInPath().path == executablePath {
                return true
            }
            return false
        }
        if let duplicate {
            duplicate.activate(options: [.activateAllWindows])
            exit(0)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Finder / LaunchServices picks up CFBundleIconFile from the bundle.
        // Don't eagerly load the 1024 px icon into NSApplication: that alone
        // adds ~8 MB to the fresh-launch footprint for an LSUIElement app.
        statusBar = StatusBarController()
    }

    func applicationWillTerminate(_ notification: Notification) {
        statusBar?.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

/// Borderless non-activating panel used instead of `NSPopover`.
///
/// `NSPopover`'s vibrancy/backdrop window pulls in tens of megabytes of
/// IOSurface and window-server graphics buffers. A plain transparent panel
/// with a shadow has one backing store, and the rounded background is drawn by
/// `PopoverView` itself.
@MainActor
final class PopoverPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class StatusBarController: NSObject {
    private let model: MonitorModel
    private let statusItem: NSStatusItem
    private var panel: PopoverPanel?
    private var hosting: PopoverViewController?
    private var previousApp: NSRunningApplication?
    private var openedAt = Date.distantPast
    private var openedAtLocation = NSPoint.zero
    private var eventMonitor: Any?
    private var keyMonitor: Any?
    private let statusRenderer = StatusItemRenderer()

    override init() {
        model = MonitorModel()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "speedometer", accessibilityDescription: "SysPeek")
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.setAccessibilityLabel("SysPeek")
            button.toolTip = "左上：CPU　左下：内存　右上：网络 ↓下行 ↑上行　右下：磁盘 R读 W写"
        }

        model.onMenuBarTitleChange = { [weak self] title in
            self?.applyTitle(title)
        }
        // No initial applyTitle(): the empty snapshot would briefly show
        // "0/0 R0 W0". The icon appears immediately and the real numbers
        // arrive with the first snapshot (~0.4 s).

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidResignActive(_:)),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ] {
            workspaceCenter.addObserver(self, selector: #selector(systemWillSleep(_:)), name: name, object: nil)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    /// Stops the engine and observers when the app terminates.
    func shutdown() {
        removeMonitors()
        model.stop()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    private func applyTitle(_ title: String) {
        let parts = StatusItemRenderer.split(title)
        guard let button = statusItem.button else { return }
        button.image = statusRenderer.image(cpuMemory: parts.cpuMemory, network: parts.network, disk: parts.disk)
        button.imagePosition = .imageOnly
        button.title = ""
        button.setAccessibilityValue(Self.accessibilitySummary(for: parts))
    }

    private static func accessibilitySummary(
        for parts: (cpuMemory: String, network: String, disk: String)
    ) -> String {
        var pieces: [String] = []
        let left = parts.cpuMemory.split(separator: "/").map(String.init)
        if left.count == 2 {
            pieces.append("CPU \(left[0])%")
            pieces.append("内存 \(left[1])%")
        }
        for token in parts.network.split(separator: " ") {
            if let text = rateDescription(String(token), group: "网络") { pieces.append(text) }
        }
        for token in parts.disk.split(separator: " ") {
            if let text = rateDescription(String(token), group: "") { pieces.append(text) }
        }
        return pieces.joined(separator: "，")
    }

    private static func rateDescription(_ token: String, group: String) -> String? {
        guard let symbol = token.first else { return nil }
        let rest = String(token.dropFirst())
        let name: String
        switch symbol {
        case "↓": name = "\(group)下行"
        case "↑": name = "\(group)上行"
        case "R": name = "磁盘读"
        case "W": name = "磁盘写"
        default: return nil
        }
        var number = rest
        var unit = "B/s"
        if let last = rest.last, rest.count > 1,
           let mapped = ["B": "B/s", "K": "KB/s", "M": "MB/s", "G": "GB/s", "T": "TB/s"][String(last)] {
            number = String(rest.dropLast())
            unit = mapped
        }
        return "\(name) \(number) \(unit)"
    }

    @objc private func togglePopover(_ sender: Any?) {
        if let panel, panel.isVisible {
            closePopover(restoreFocus: true)
            return
        }
        if let stalePanel = panel {
            // A panel exists but is not visible (e.g. a previous activation
            // race or display change hid it). Drop it before creating a fresh
            // one so every click has a visible result.
            removeMonitors()
            hosting?.content.onPreferredHeightChange = nil
            stalePanel.contentViewController = nil
            self.panel = nil
            self.hosting = nil
        }
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = frontmost
        } else {
            previousApp = nil
        }

        let hosting = PopoverViewController(model: model)
        let content = hosting.content
        content.onPreferredHeightChange = { [weak self] height in
            self?.resizePanel(toHeight: height)
        }

        let size = content.preferredSize
        // Deliberately no `.nonactivatingPanel`: on macOS 27 that style makes a
        // live-updating panel fall onto a separate GPU composition path that
        // adds ~50 MB of IOSurface/graphics buffers. A normal borderless panel
        // is key-capable via PopoverPanel and stays at ~26 MB while open.
        let panel = PopoverPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        // Activation from a status-item click can race: the app may briefly
        // resign active right after opening. An NSPanel hides on deactivate by
        // default, which made the popup disappear intermittently. Keep the
        // panel visible; clicking outside still closes it via the global mouse
        // monitor below.
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.contentViewController = hosting

        self.hosting = hosting
        self.panel = panel

        // Switch the engine to full sampling; the panel is sized to the latest
        // known content now and resizes when the first async sample arrives.
        model.setExpanded(true)
        let finalSize = content.preferredSize
        panel.setContentSize(finalSize)
        positionPanel(panel, size: finalSize)

        NSApp.activate()
        openedAt = Date()
        openedAtLocation = NSEvent.mouseLocation
        panel.makeKeyAndOrderFront(nil)
        // Status item clicks can race with the app activation; the panel is
        // already on screen by now, so make sure it actually becomes key.
        DispatchQueue.main.async { [weak self, weak panel] in
            guard let self, let panel, self.panel === panel, panel.isVisible else { return }
            NSApp.activate()
            panel.makeKey()
        }
        installMonitors()
    }

    private func positionPanel(_ panel: NSPanel, size: NSSize? = nil) {
        let width = size?.width ?? panel.frame.width
        let height = size?.height ?? panel.frame.height
        guard let button = statusItem.button,
              let buttonWindow = button.window,
              let screen = buttonWindow.screen ?? NSScreen.main
        else { return }
        let buttonRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame
        var x = buttonRect.midX - width / 2
        x = min(max(x, visible.minX + 8), visible.maxX - width - 8)
        var y = buttonRect.minY - height - 6
        // Keep the whole panel on screen on small displays.
        let minY = visible.minY + 8
        let maxY = visible.maxY - height - 8
        y = maxY >= minY ? min(max(y, minY), maxY) : minY
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }

    private func resizePanel(toHeight height: CGFloat) {
        guard let panel, panel.isVisible else { return }
        let size = NSSize(width: PopoverView.preferredWidth, height: ceil(height))
        if abs(panel.frame.height - size.height) > 0.5 || abs(panel.frame.width - size.width) > 0.5 {
            panel.setContentSize(size)
            positionPanel(panel, size: size)
        }
    }

    private func installMonitors() {
        removeMonitors()
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self else { return }
            let location = NSEvent.mouseLocation
            // The click that opens the panel can be re-posted by the menu bar
            // as another leftMouseDown. Do not treat it (or any click on the
            // status item itself) as an outside click.
            let sinceOpen = Date().timeIntervalSince(self.openedAt)
            if sinceOpen < 0.35 {
                let dx = location.x - self.openedAtLocation.x
                let dy = location.y - self.openedAtLocation.y
                if dx * dx + dy * dy < 20 * 20 { return }
            }
            if self.statusItemScreenFrame.insetBy(dx: -2, dy: -2).contains(location) { return }
            self.closePopover(restoreFocus: false)
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.closePopover(restoreFocus: true)
                return nil
            }
            return event
        }
    }

    @objc private func applicationDidResignActive(_ notification: Notification) {
        guard let panel, panel.isVisible else { return }
        // Opening the panel can briefly resign active before it becomes key.
        if Date().timeIntervalSince(openedAt) < 0.5 { return }
        closePopover(restoreFocus: false)
    }

    @objc private func screenParametersChanged(_ notification: Notification) {
        guard let panel, panel.isVisible else { return }
        positionPanel(panel)
    }

    @objc private func systemWillSleep(_ notification: Notification) {
        guard let panel, panel.isVisible else { return }
        closePopover(restoreFocus: false)
    }

    private var statusItemScreenFrame: NSRect {
        guard let button = statusItem.button, let window = button.window else { return .zero }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    private func removeMonitors() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func closePopover(restoreFocus: Bool) {
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)
        model.setExpanded(false)
        removeMonitors()

        let previous = previousApp
        previousApp = nil
        if restoreFocus, let previous, !previous.isTerminated {
            // Hand activation back to the app the user came from, otherwise
            // keystrokes keep landing in this accessory app with no key window.
            NSApp.yieldActivation(to: previous)
            previous.activate(options: [])
        }

        let closing = panel
        DispatchQueue.main.async { [weak self] in
            guard let self, self.panel === closing else { return }
            self.hosting?.content.onPreferredHeightChange = nil
            closing.contentViewController = nil
            self.panel = nil
            self.hosting = nil
        }
    }
}
