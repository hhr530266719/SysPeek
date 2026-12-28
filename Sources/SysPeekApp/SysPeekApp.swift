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

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Finder / LaunchServices picks up CFBundleIconFile from the bundle.
        // Don't eagerly load the 1024 px icon into NSApplication: that alone
        // adds ~8 MB to the fresh-launch footprint for an LSUIElement app.
        statusBar = StatusBarController()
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
    private var lastClose = Date.distantPast
    private var eventMonitor: Any?
    private var keyMonitor: Any?
    // 11 pt instead of the 13 pt system size trims the status item width by
    // another ~15% while staying legible for monospaced digits.
    // Left column: CPU/memory slightly larger and vertically centred. Right
    // column: network and disk as two 9 pt rows, horizontally centred on the
    // same axis. The whole item is ~132 pt wide.
    private let statusLeftFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
    private let statusRightFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular)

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
            button.toolTip = "左侧：CPU/内存　右上：网络 ↓下行 ↑上行　右下：磁盘 R读 W写"
        }

        model.onMenuBarTitleChange = { [weak self] title in
            self?.applyTitle(title)
        }
        applyTitle(model.menuBarTitle)
    }

    private func applyTitle(_ title: String) {
        let lines = title.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let cpuMemory = lines.count > 0 ? lines[0] : ""
        let network = lines.count > 1 ? lines[1] : ""
        let disk = lines.count > 2 ? lines[2] : ""
        guard let button = statusItem.button else { return }
        button.image = makeStatusImage(cpuMemory: cpuMemory, network: network, disk: disk)
        button.imagePosition = .imageOnly
        button.title = ""
        button.setAccessibilityValue([cpuMemory, network, disk].filter { !$0.isEmpty }.joined(separator: "  "))
    }

    /// Draws a compact two-column menu-bar label as a template NSImage:
    ///
    ///     speedometer  CPU/MEM    ↓2.2M ↑77K
    ///                              R3.3M W12K
    ///
    /// CPU/memory sits vertically centred on the left; network and disk are
    /// two horizontally centred rows on the right, so they are symmetric.
    private func makeStatusImage(cpuMemory: String, network: String, disk: String) -> NSImage {
        let leftWidth = measureStatusText(cpuMemory, font: statusLeftFont)
        let networkWidth = measureStatusText(network, font: statusRightFont)
        let diskWidth = measureStatusText(disk, font: statusRightFont)
        let rightWidth = max(networkWidth, diskWidth)

        let iconWidth: CGFloat = 14
        let iconGap: CGFloat = 3
        let columnGap: CGFloat = 5
        let pad: CGFloat = 3
        let height: CGFloat = 22
        let width = pad + iconWidth + iconGap + leftWidth + columnGap + rightWidth + pad
        let leftAttributes: [NSAttributedString.Key: Any] = [
            .font: statusLeftFont,
            .foregroundColor: NSColor.black,
        ]
        let rightAttributes: [NSAttributedString.Key: Any] = [
            .font: statusRightFont,
            .foregroundColor: NSColor.black,
        ]

        let image = NSImage(size: NSSize(width: width, height: height), flipped: true) { rect in
            NSColor.clear.setFill()
            rect.fill()
            if let base = NSImage(systemSymbolName: "speedometer", accessibilityDescription: nil) {
                let configuration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
                let symbol = base.withSymbolConfiguration(configuration) ?? base
                let symbolRect = NSRect(x: pad, y: (height - 14) / 2, width: iconWidth, height: 14)
                symbol.draw(in: symbolRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }

            let leftX = pad + iconWidth + iconGap
            NSAttributedString(string: cpuMemory, attributes: leftAttributes)
                .draw(at: NSPoint(x: leftX, y: 4.5))

            let rightX = leftX + leftWidth + columnGap
            NSAttributedString(string: network, attributes: rightAttributes)
                .draw(at: NSPoint(x: rightX + (rightWidth - networkWidth) / 2, y: 0.5))
            if !disk.isEmpty {
                NSAttributedString(string: disk, attributes: rightAttributes)
                    .draw(at: NSPoint(x: rightX + (rightWidth - diskWidth) / 2, y: 11.5))
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    private func measureStatusText(_ text: String, font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    @objc private func togglePopover(_ sender: Any?) {
        if let panel, panel.isVisible {
            closePopover()
            return
        }
        // Clicking the status item while the panel is open closes it.
        if Date().timeIntervalSince(lastClose) < 0.25 { return }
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
        guard let button = statusItem.button else { return }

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

        // Switch the engine to full sampling and publish one pass before the
        // panel appears, then size it once to the measured content height.
        model.setExpanded(true)
        let finalSize = content.preferredSize
        panel.setContentSize(finalSize)
        positionPanel(panel, size: finalSize)

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        // Status item clicks can race with the app activation; the panel is
        // already on screen by now, so make sure it actually becomes key.
        DispatchQueue.main.async { [weak self, weak panel] in
            guard let self, let panel, self.panel === panel, panel.isVisible else { return }
            NSApp.activate(ignoringOtherApps: true)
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
        let y = buttonRect.minY - height - 6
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
            self?.closePopover()
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.closePopover()
                return nil
            }
            return event
        }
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

    private func closePopover() {
        guard let panel, panel.isVisible else { return }
        lastClose = Date()
        panel.orderOut(nil)
        model.setExpanded(false)
        removeMonitors()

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
